import AppKit
import Foundation
import Observation
import SwiftData

/// Composition root: owns long-lived services shared by all views.
@MainActor
@Observable
final class AppServices {
    let container: ModelContainer
    let keychain: KeychainStore
    let proxySecrets: ProxySecretStore
    let hostKeyPrompts: HostKeyPromptCenter
    let pool: SSHConnectionPool
    let keyManager: KeyManager
    let logStore: LogStore
    let knownHosts: KnownHostsLookup?
    let monitoring: MonitoringService
    let serviceControl: ServiceControl
    let alerts: AlertCenter
    let tunnel: TunnelService
    let deployer: ChainDeployer
    let chainStatus: ChainStatusService
    let components: ComponentStore

    @ObservationIgnored private var workspaces: [UUID: TerminalWorkspace] = [:]
    /// Runners outlive their screens, so results and the «Отменить» button survive switching tabs. nil key — «Команды».
    @ObservationIgnored private var commandRunners: [UUID?: CommandRunner] = [:]
    /// Unsaved rule edits per server, kept until they are applied or reverted.
    @ObservationIgnored var rulesDrafts: [UUID: RulesDraft] = [:]

    init(container: ModelContainer, demo: Bool = false) {
        let keychain = KeychainStore.shared
        // Reuse host keys already trusted in ~/.ssh/known_hosts (not in demo mode and not under XCTest).
        var knownHosts: KnownHostsLookup?
        if !demo, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            knownHosts = { SystemKnownHosts.lookup(host: $0, port: $1) }
        }
        let prompts = HostKeyPromptCenter()
        let context = container.mainContext

        let pool = SSHConnectionPool(
            keyProvider: { try keychain.key(id: $0) },
            prompter: { challenge in await prompts.prompt(challenge) },
            onHostKeyLearned: { serverID, keyLine in
                // The ModelContext belongs to the main actor: touch it only from there (the container is Sendable).
                await MainActor.run {
                    let context = container.mainContext
                    if let server = try? context.fetch(FetchDescriptor<Server>()).first(where: { $0.id == serverID }) {
                        server.hostKey = keyLine
                        try? context.save()
                    }
                }
            },
            knownHosts: knownHosts
        )

        self.container = container
        self.keychain = keychain
        self.proxySecrets = ProxySecretStore(keychain: keychain)
        self.knownHosts = knownHosts
        self.hostKeyPrompts = prompts
        self.pool = pool
        self.keyManager = KeyManager(context: context, keychain: keychain, pool: pool)
        self.logStore = .shared
        self.monitoring = MonitoringService(pool: pool, demo: demo)
        self.serviceControl = ServiceControl(pool: pool)
        let systemNotifier = SystemNotifier()
        let alerts = AlertCenter(context: context, notifier: systemNotifier, systemNotifier: systemNotifier)
        self.alerts = alerts
        let components = ComponentStore()
        self.components = components
        self.tunnel = TunnelService(pool: pool, managesAgent: !demo)
        self.deployer = ChainDeployer(pool: pool, components: components)
        self.chainStatus = ChainStatusService(pool: pool, notifier: demo ? nil : systemNotifier)
        let status = self.chainStatus
        tunnel.onStateChange = { state in status.tunnelChanged(state) }

        if !demo, KeychainStore.currentBacking == .dataProtection {
            // One-time move of keys from the login keychain; items that fail to copy stay where they are.
            Task.detached(priority: .utility) { KeychainStore.shared.migrateLegacyItems() }
        }

        if !demo {
            // Retention and size limits: once at launch and then daily.
            let store = LogStore.shared
            Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    store.prune()
                    try? await Task.sleep(for: .seconds(86_400))
                }
            }
        }

        if !demo {
            // Nobody may be looking at the window (menu bar only): tell the user a key waits for confirmation.
            prompts.onNeedsAttention = { challenge in
                let visible = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized }
                if !visible || !NSApp.isActive {
                    Task {
                        await systemNotifier.send(
                            title: "Требуется подтверждение ключа сервера",
                            body: "\(challenge.host):\(challenge.port) — \(challenge.fingerprint)"
                        )
                    }
                }
                if !visible {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                }
            }
        }
        monitoring.onTick = { config, state in alerts.handle(config: config, state: state) }

        SnippetSeeder.seedIfNeeded(context: context)

        if !demo { startChainOnLaunch() }
    }

    // MARK: Chain

    /// The single chain this Mac uses (one administrator, one Mac): the first one created.
    func currentChain() -> ChainConfig? {
        let context = container.mainContext
        guard let chain = try? context.fetch(FetchDescriptor<Chain>(sortBy: [SortDescriptor(\.createdAt)])).first else {
            return nil
        }
        let nodes = (try? context.fetch(FetchDescriptor<ChainNode>())) ?? []
        let servers = (try? context.fetch(FetchDescriptor<Server>())) ?? []
        return chain.config(nodes: nodes, servers: servers)
    }

    /// Re-reads the chain after edits: restarts status polling and, if running, the tunnel.
    func chainDidChange() {
        dropUnavailableServiceMode()
        let chain = currentChain()
        chainStatus.watch(chain)
        guard let chain else {
            // Embedded tunnel stops with the chain. An installed agent is left running and reported, not killed blindly.
            tunnel.setServiceNotice(nil)
            if tunnel.state.isRunning, !tunnel.isServiceInstalled { tunnel.stop() }
            tunnel.reconcileWithoutChain()
            return
        }
        refreshServiceNotice(chain)
        if tunnel.state.isRunning {
            startTunnel(chain) // no-op when the transport fingerprint did not change
        } else if tunnel.isServiceInstalled, !chain.tunnelAsService {
            tunnel.stop() // «Работать как служба» was switched off while the app did not hold the tunnel
        }
    }

    /// The switch follows the real mode: service mode stays on only when the LaunchAgent can log in.
    func requestTunnelAsService(_ on: Bool, chain: Chain) {
        guard on else {
            chain.tunnelAsService = false
            tunnel.setServiceNotice(nil)
            chainDidChange()
            return
        }
        guard let config = currentChain(), config.id == chain.id, let ingress = config.ingress else {
            chain.tunnelAsService = false
            tunnel.setServiceNotice("Службу включить нельзя: у цепочки нет ingress.")
            return
        }
        let decision = serviceDecision(ingress: ingress.server, localPort: config.localSocksPort)
        guard decision.mode == .service else {
            chain.tunnelAsService = false
            tunnel.setServiceNotice(decision.notice)
            return
        }
        chain.tunnelAsService = true
        tunnel.setServiceNotice(nil)
        chainDidChange()
    }

    /// What the user should be told about the chain as a whole.
    var chainHealth: ChainStatusService.Health {
        chainStatus.overall(tunnel: tunnel.state, traffic: tunnel.traffic, networkAvailable: tunnel.networkAvailable)
    }

    func startTunnel(_ chain: ChainConfig, adoptInstalled: Bool = false) {
        guard let ingress = chain.ingress else {
            tunnel.setServiceNotice(nil)
            tunnel.stop() // the ingress server was deleted: do not keep a tunnel to it
            return
        }
        // mihomo on the ingress listens on the default SOCKS port that `rulesd install` writes into node.yaml.
        let decision = serviceDecision(
            ingress: ingress.server, localPort: chain.localSocksPort, requestedService: chain.tunnelAsService
        )
        if chain.tunnelAsService, decision.mode != .service {
            dropUnavailableServiceMode()
        }
        tunnel.start(
            chainID: chain.id,
            ingress: ingress.server,
            localPort: chain.localSocksPort,
            remotePort: 1080,
            mode: decision.mode,
            // Adopting only makes sense when the service can actually run.
            adoptInstalled: adoptInstalled && decision.mode == .service
        )
    }

    private func refreshServiceNotice(_ chain: ChainConfig) {
        guard let ingress = chain.ingress else {
            tunnel.setServiceNotice(nil)
            return
        }
        let available = serviceDecision(ingress: ingress.server, localPort: chain.localSocksPort, requestedService: true)
        if chain.tunnelAsService {
            tunnel.setServiceNotice(available.notice)
        } else if available.mode == .service {
            // The earlier refusal no longer applies: the ingress can use the service.
            tunnel.setServiceNotice(nil)
        }
    }

    private func serviceDecision(
        ingress: ServerConfig, localPort: Int, requestedService: Bool = true
    ) -> TunnelStartPolicy.Decision {
        TunnelStartPolicy.decide(
            requestedService: requestedService,
            ingress: ingress,
            localPort: localPort,
            remotePort: 1080,
            agentSocket: SSHAgentClient.defaultSocketPath()
        )
    }

    /// A saved «on» that cannot start is cleared, so the switch does not claim the service is running.
    private func dropUnavailableServiceMode() {
        guard let config = currentChain(), config.tunnelAsService, let ingress = config.ingress else { return }
        let decision = serviceDecision(ingress: ingress.server, localPort: config.localSocksPort)
        guard decision.mode != .service else { return }
        let context = container.mainContext
        if let model = try? context.fetch(FetchDescriptor<Chain>()).first(where: { $0.id == config.id }) {
            model.tunnelAsService = false
            try? context.save()
        }
        tunnel.setServiceNotice(decision.notice)
    }

    private func startChainOnLaunch() {
        let context = container.mainContext
        dropUnavailableServiceMode()
        guard let chain = currentChain() else {
            tunnel.setServiceNotice(nil)
            tunnel.reconcileWithoutChain()
            return
        }
        chainStatus.watch(chain)
        refreshServiceNotice(chain)
        let deployer = self.deployer
        Task { await deployer.reconcile(chain) }
        let autoStart = (try? context.fetch(FetchDescriptor<Chain>()))?.first { $0.id == chain.id }?.tunnelAutoStart ?? false
        if autoStart {
            startTunnel(chain)
        } else if tunnel.isServiceInstalled {
            // The service kept working while the app was closed: show it, or remove it if it is no longer wanted.
            if chain.tunnelAsService { startTunnel(chain, adoptInstalled: true) } else { tunnel.stop() }
        }
    }

    // MARK: Commands

    func commandRunner(for serverID: UUID?) -> CommandRunner {
        if let existing = commandRunners[serverID] { return existing }
        let runner = CommandRunner(pool: pool, logStore: logStore)
        commandRunners[serverID] = runner
        return runner
    }

    // MARK: Terminals

    func terminalWorkspace(for server: Server) -> TerminalWorkspace {
        if let existing = workspaces[server.id] { return existing }
        let workspace = TerminalWorkspace(
            serverProvider: { [server] in server.config },
            pool: pool,
            logStore: logStore
        )
        workspaces[server.id] = workspace
        return workspace
    }

    /// Lets the user confirm (or re-check after a refusal) the host key of a server whose monitoring stalled on it.
    func verifyHostKey(of server: Server) {
        let config = server.config
        Task {
            await pool.clearHostKeyRejection(config.id)
            _ = try? await pool.connection(for: config, interactive: true)
            monitoring.refreshNow(config.id)
        }
    }

    // MARK: Server lifecycle

    /// Tears down everything attached to a server (terminals, connection) before it is deleted.
    func detach(serverID: UUID) async {
        workspaces.removeValue(forKey: serverID)?.closeAll()
        commandRunners.removeValue(forKey: serverID)?.cancelAll()
        rulesDrafts[serverID] = nil
        monitoring.stop(serverID)
        await pool.forget(serverID)
    }
}
