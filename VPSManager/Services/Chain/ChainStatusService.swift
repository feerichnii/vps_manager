import Foundation
import Observation

/// Health of one chain, refreshed every 30 s while the app runs: `rulesd status` and `rulesd diff` on every node.
/// Sends a notification when the tunnel, a link or the fallback group changes (see `ChainAlert`).
@MainActor
@Observable
final class ChainStatusService {
    struct NodeState: Sendable, Equatable {
        var status: NodeStatus?
        var diff: RulesDiff?
        var error: String?
        var checkedAt: Date?
    }

    /// Overall verdict for the menu bar icon.
    enum Health: Equatable {
        case unknown
        case ok
        case degraded(String)
        case down(String)
    }

    private(set) var nodes: [UUID: NodeState] = [:]
    private(set) var chainID: UUID?

    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let notifier: AlertNotifier?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var config: ChainConfig?
    @ObservationIgnored private var tracker = ChainAlertTracker()

    static let interval: TimeInterval = 30

    init(pool: SSHConnectionPool, notifier: AlertNotifier?) {
        self.pool = pool
        self.notifier = notifier
    }

    func watch(_ chain: ChainConfig?) {
        guard chain != config else { return }
        loop?.cancel()
        config = chain
        chainID = chain?.id
        nodes = [:]
        tracker = ChainAlertTracker()
        guard let chain else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh(chain)
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    func refreshNow() {
        guard let config else { return }
        Task { await refresh(config) }
    }

    /// The group on the ingress that carries traffic and its currently selected member.
    var activeEgress: (group: String, member: String)? {
        guard let ingress = config?.ingress, let group = nodes[ingress.id]?.status?.groups.first(where: { $0.name == ChainDeployer.egressGroup }),
              let now = group.now else { return nil }
        return (group.name, now)
    }

    var pendingChanges: Int {
        nodes.values.reduce(0) { total, state in
            guard let diff = state.diff, diff.pending else { return total }
            return total + diff.added.count + diff.removed.count + (diff.default == nil ? 0 : 1) + (diff.reordered ? 1 : 0)
                + (diff.nodeChanged && diff.added.isEmpty && diff.removed.isEmpty ? 1 : 0)
        }
    }

    var health: Health {
        guard let config, !nodes.isEmpty else { return .unknown }
        for node in config.nodes {
            guard let state = nodes[node.id] else { return .unknown }
            if let error = state.error { return .down("\(node.server.name): \(error)") }
            if state.status?.mihomo.active == false { return .down("\(node.server.name): mihomo не запущен") }
        }
        guard let ingress = config.ingress, let status = nodes[ingress.id]?.status else { return .unknown }
        let dead = status.links.filter { $0.alive == false || $0.unit != "active" }
        if !dead.isEmpty, dead.count == status.links.count { return .down("все связи с egress недоступны") }
        if let active = activeEgress, let first = config.egress.first?.linkName, active.member != first {
            return .degraded("работает резервный \(active.member)")
        }
        if !dead.isEmpty { return .degraded("недоступно: " + dead.map(\.name).joined(separator: ", ")) }
        return .ok
    }

    /// Called by the tunnel on every state change; `connecting` is ignored because it is not a verdict.
    func tunnelChanged(_ state: TunnelService.State) {
        let reading: TunnelReading
        switch state {
        case .connecting: return
        case .stopped: reading = .stopped
        case .up: reading = .up
        case .reconnecting(let reason), .failed(let reason): reading = .down(reason)
        }
        guard let config else { return }
        for alert in tracker.tunnel(reading) { send(alert, chain: config) }
    }

    private func refresh(_ chain: ChainConfig) async {
        let client = RulesdClient(pool: pool)
        for node in chain.nodes {
            var state = NodeState(checkedAt: .now)
            do {
                state.status = try await client.status(on: node.server)
                state.diff = try? await client.diff(on: node.server)
            } catch {
                state.error = describe(error)
            }
            guard config?.id == chain.id else { return }
            nodes[node.id] = state
        }
        notifyChanges(chain)
    }

    private func notifyChanges(_ chain: ChainConfig) {
        guard let ingress = chain.ingress, let status = nodes[ingress.id]?.status else { return }
        for link in status.links {
            let alive = link.alive ?? (link.unit == "active" && link.listening)
            if let alert = tracker.link(name: link.name, alive: alive) { send(alert, chain: chain) }
        }
        if let alert = tracker.egress(member: activeEgress?.member, primary: chain.egress.first?.linkName) {
            send(alert, chain: chain)
        }
    }

    private func send(_ alert: ChainAlert, chain: ChainConfig) {
        guard let notifier, AlertSettings.enabled else { return }
        if alert.isRecovery, !AlertSettings.notifyOnRecovery { return }
        let body = [chain.name, alert.detail].compactMap { $0 }.joined(separator: " · ")
        let title = alert.title
        Task { await notifier.send(title: title, body: body) }
    }
}
