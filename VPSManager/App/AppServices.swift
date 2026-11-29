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
    let hostKeyPrompts: HostKeyPromptCenter
    let pool: SSHConnectionPool
    let keyManager: KeyManager
    let logStore: LogStore
    let knownHosts: KnownHostsLookup?
    let monitoring: MonitoringService
    let serviceControl: ServiceControl
    let alerts: AlertCenter

    @ObservationIgnored private var workspaces: [UUID: TerminalWorkspace] = [:]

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
        monitoring.stop(serverID)
        await pool.forget(serverID)
    }
}
