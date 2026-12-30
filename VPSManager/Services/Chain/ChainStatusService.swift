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
        /// The servers are fine, but the tunnel is switched off: no traffic goes through the chain.
        case off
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
    var activeEgress: (group: String, member: String)? { Self.activeEgress(config: config, nodes: nodes) }

    nonisolated static func activeEgress(config: ChainConfig?, nodes: [UUID: NodeState]) -> (group: String, member: String)? {
        guard let ingress = config?.ingress, let group = nodes[ingress.id]?.status?.groups.first(where: { $0.name == ChainDeployer.egressGroup }),
              let now = group.now else { return nil }
        return (group.name, now)
    }

    var pendingChanges: Int { Self.pendingChanges(nodes) }

    nonisolated static func pendingChanges(_ nodes: [UUID: NodeState]) -> Int {
        nodes.values.reduce(0) { total, state in
            guard let diff = state.diff, diff.pending else { return total }
            let listed = diff.added.count + diff.removed.count + (diff.default == nil ? 0 : 1) + (diff.reordered ? 1 : 0)
                + (diff.nodeChanged && diff.added.isEmpty && diff.removed.isEmpty ? 1 : 0)
                + (diff.secretChanged == true ? 1 : 0)
            // Older nodes may report pending without explaining what changed (`changes_known=false`).
            // Do not invent a fake "1 change": show the reason separately in the UI.
            if listed == 0, !diff.changesKnown { return total }
            // pending with nothing listed but known changes (for example, secret state unknown) still counts as one.
            return total + max(listed, 1)
        }
    }

    /// State of the servers only. What the user sees is `overall`, which also needs the tunnel and the traffic check.
    var health: Health { Self.health(config: config, nodes: nodes) }
    /// When the verdict last became unknown; nil while it is known.
    private var unknownSince: Date?

    /// `.ok` needs positive evidence: the ingress controller answered and at least one link is alive.
    /// A status that merely lacks complaints (no checks yet, an older rulesd without `runtime_state`) is `.unknown`.
    nonisolated static func health(config: ChainConfig?, nodes: [UUID: NodeState]) -> Health {
        guard let config else { return .unknown }
        guard let ingress = config.ingress else { return .down("сервер ingress удалён из приложения: измените цепочку") }
        guard !config.egress.isEmpty else { return .down("в цепочке не осталось egress: измените цепочку") }
        guard let ingressState = nodes[ingress.id] else { return .unknown }
        if let problem = Self.problem(of: ingress, ingressState) { return .down(problem) }
        guard let status = ingressState.status else { return .unknown }

        let dead = status.links.filter { $0.alive == false || $0.unit != "active" }
        if !dead.isEmpty, dead.count == status.links.count { return .down("все связи с egress недоступны") }

        // One broken egress leaves the chain working as long as another one can carry the traffic.
        var problems: [String] = []
        for node in config.egress {
            guard let state = nodes[node.id] else { return .unknown }
            if let problem = Self.problem(of: node, state) { problems.append(problem) }
        }
        if problems.count == config.egress.count { return .down(problems.joined(separator: "; ")) }

        if let active = activeEgress(config: config, nodes: nodes), let first = config.egress.first?.linkName, active.member != first {
            problems.insert("работает резервный \(active.member)", at: 0)
        }
        if !dead.isEmpty { problems.append("недоступно: " + dead.map(\.name).joined(separator: ", ")) }
        if status.runtimeState == .degraded { problems.append("\(ingress.server.name): сервер сообщает о деградации") }
        for node in [ingress] + config.egress {
            guard let state = nodes[node.id]?.status else { continue }
            if let why = state.recoveryJournalError, !why.isEmpty {
                problems.append("\(node.server.name): журнал операций не читается (\(why)), см. docs/RECOVERY.md")
            } else if state.installPending == true {
                problems.append("\(node.server.name): прерванное обновление, следующая установка или apply сначала вернёт прежнюю версию")
            } else if state.recoveryPending == true {
                problems.append("\(node.server.name): незакрытая операция, следующая установка или apply начнёт с восстановления")
            }
        }
        guard problems.isEmpty else { return .degraded(problems.joined(separator: "; ")) }
        let proven = status.mihomo.controller && status.links.contains { $0.alive == true && $0.unit == "active" }
        return proven ? .ok : .unknown
    }

    /// Verdict for the whole path: servers, tunnel and the end-to-end traffic check.
    func overall(tunnel: TunnelService.State, traffic: TunnelService.TrafficState, networkAvailable: Bool = true) -> Health {
        let active = activeEgress?.member
        let expected = config?.egress.first { $0.linkName == active }?.expectedEgressIP
        return Self.combine(nodes: health, tunnel: tunnel, traffic: traffic, expectedIP: expected, networkAvailable: networkAvailable)
    }

    nonisolated static func combine(
        nodes: Health, tunnel: TunnelService.State, traffic: TunnelService.TrafficState, expectedIP: String?, networkAvailable: Bool = true
    ) -> Health {
        // Priority order, fixed: stopped is "off" whatever the network or the servers say; then the local network;
        // then the tunnel; then the servers; then the external probe.
        if case .stopped = tunnel { return .off }
        if !networkAvailable { return .unknown }
        switch tunnel {
        case .stopped: return .off
        case .connecting: return .unknown
        case .reconnecting(let why): return .down("туннель переподключается: \(why)")
        case .failed(let why): return .down("туннель не запущен: \(why)")
        case .up: break
        }
        if case .down = nodes { return nodes }
        // The probe depends on an external endpoint: its failure is degraded, never down. Down needs local evidence
        // (tunnel, server readiness), which was checked above.
        switch traffic {
        case .failed(.unreachable(let why)):
            return .degraded("внешняя проверка не прошла через цепочку: \(why)")
        case let .ok(ip, _, _):
            if case .mismatch(let expected, let observed) = TrafficProbe.EgressCheck.evaluate(observed: ip, expected: expectedIP) {
                return .degraded("выходной IP \(observed), ожидался \(expected)")
            }
        case .unknown, .failed(.probeUnavailable):
            break
        }
        return nodes
    }

    func unknownBanner(tunnel: TunnelService.State, networkAvailable: Bool, now: Date = .now) -> (title: String, message: String) {
        let stale = unknownDuration(now: now) >= Self.interval * 2
        let title = stale ? "Состояние не подтверждено" : "Проверяю цепочку…"
        return (title, unknownReason(tunnel: tunnel, networkAvailable: networkAvailable))
    }

    /// Since when the verdict has been unknown. Counted from the moment of the transition into unknown (or from
    /// the first poll when no answer has come at all), not from the age of some old reading.
    private func unknownDuration(now: Date) -> TimeInterval {
        guard let since = unknownSince else { return 0 }
        return now.timeIntervalSince(since)
    }

    /// Keeps `unknownSince` in step with the verdict: set on entering unknown, cleared on leaving it.
    private func trackUnknownTransition() {
        if case .unknown = health {
            if unknownSince == nil { unknownSince = .now }
        } else {
            unknownSince = nil
        }
    }

    private func unknownReason(tunnel: TunnelService.State, networkAvailable: Bool) -> String {
        if !networkAvailable {
            return "на Mac нет сети: состояние узлов не подтверждается"
        }
        guard let config else { return "цепочка не выбрана" }
        guard let ingress = config.ingress else { return "в цепочке нет ingress" }
        guard let ingressState = nodes[ingress.id] else { return "ждём первый опрос узла ingress (до 30 секунд)" }
        if let error = ingressState.error { return "ingress не отвечает: \(error)" }
        guard let status = ingressState.status else { return "ответ ingress ещё не получен" }
        if !status.mihomo.controller {
            return "контроллер mihomo не ответил, подтверждение состояния недоступно"
        }
        if status.links.contains(where: { $0.alive == nil }) {
            return "mihomo ещё не проверил все связи; дождитесь следующего цикла проверки"
        }
        if nodes.values.contains(where: { state in
            guard let diff = state.diff else { return false }
            return diff.pending && !diff.changesKnown
        }) {
            return "узел старой версии не объясняет pending-изменения: обновите узел и выполните apply"
        }
        switch tunnel {
        case .connecting:
            return "туннель подключается"
        case .reconnecting(let why):
            return "туннель переподключается: \(why)"
        case .failed(let why):
            return "туннель не запущен: \(why)"
        case .stopped:
            return "туннель выключен"
        case .up:
            return "недостаточно подтверждений от узлов; обновите статус и проверьте правила"
        }
    }

    private nonisolated static func problem(of node: ChainConfig.Node, _ state: NodeState) -> String? {
        if let error = state.error { return "\(node.server.name): \(error)" }
        if state.status?.recoveryRequired == true { return "\(node.server.name): нужно ручное восстановление (docs/RECOVERY.md)" }
        if state.status?.runtimeState == .down { return "\(node.server.name): сервер сообщает, что узел не работает" }
        if state.status?.mihomo.active == false { return "\(node.server.name): mihomo не запущен" }
        return nil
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
        if unknownSince == nil, nodes.isEmpty { unknownSince = .now } // first poll: the wait starts now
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
        trackUnknownTransition()
        notifyChanges(chain)
    }

    private func notifyChanges(_ chain: ChainConfig) {
        guard let ingress = chain.ingress, let status = nodes[ingress.id]?.status else { return }
        for link in status.links {
            // `alive == nil` on a running unit is "mihomo has not checked yet", not a reading; it must not count
            // towards a debounce. A unit that is not running is a negative reading by itself.
            let alive: Bool? = link.unit == "active" ? link.alive : false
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
