import Foundation
import Observation

/// Everything the UI (and alert evaluator) knows about one monitored server.
/// Why monitoring cannot proceed until the user acts on the server's host key.
enum HostKeyIssue: Sendable, Equatable {
    /// No key is pinned yet; monitoring never asks the user by itself.
    case notConfirmed
    /// The user refused (or ignored) the fingerprint.
    case rejected
}

struct ServerMonitorState: Sendable {
    var status: ServerStatus = .unknown
    var latest: MetricsSample?
    /// Rolling in-memory history (about `MonitoringService.historyWindow`).
    var history: [MetricsSample] = []
    var dockerAvailability: DockerAvailability = .unknown
    var containers: [DockerContainer] = []
    /// `nil` until the first extended collection; `[]` means "nothing failed".
    var failedUnits: [FailedUnit]?
    var lastUpdate: Date?
    /// Consecutive failed ticks.
    var consecutiveFailures = 0
    /// When the current offline streak started.
    var offlineSince: Date?
    var isRefreshing = false
    var hostKeyIssue: HostKeyIssue?
}

/// Polls enabled servers over SSH while the app is running.
@MainActor
@Observable
final class MonitoringService {
    static let historyWindow: TimeInterval = 3600
    static let maxHistoryPoints = 1200
    /// How often (in seconds) the heavier docker/systemd collection runs.
    static let extendedPeriod: TimeInterval = 30
    static let maxBackoff: TimeInterval = 300

    private(set) var states: [UUID: ServerMonitorState] = [:]

    /// Called on the main actor after every tick (success or failure). Used by the alert evaluator.
    @ObservationIgnored var onTick: ((ServerConfig, ServerMonitorState) -> Void)?

    @ObservationIgnored private let pool: SSHConnectionPool
    /// Demo mode: no SSH polling, states are injected by `DemoData`.
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private let probe: @Sendable (String, Int) async -> Bool
    @ObservationIgnored private var configs: [UUID: ServerConfig] = [:]
    @ObservationIgnored private var identities: [UUID: Identity] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    /// The part of the config whose change requires restarting a polling loop.
    private struct Identity: Equatable {
        let host: String
        let port: Int
        let username: String
        let keyID: UUID?
        let interval: Double
    }

    init(
        pool: SSHConnectionPool,
        probe: @escaping @Sendable (String, Int) async -> Bool = { host, port in
            await ReachabilityProbe.isReachable(host: host, port: port)
        },
        demo: Bool = false
    ) {
        self.pool = pool
        self.probe = probe
        self.isDemo = demo
    }

    /// Demo mode only: sets the state shown for a server without touching the network.
    func injectDemoState(_ state: ServerMonitorState, for id: UUID) {
        guard isDemo else { return }
        states[id] = state
    }

    func state(for id: UUID) -> ServerMonitorState {
        states[id] ?? ServerMonitorState()
    }

    func isMonitoring(_ id: UUID) -> Bool { tasks[id] != nil }

    // MARK: Lifecycle

    /// Reconciles running loops with the current list of servers.
    func sync(with servers: [ServerConfig]) {
        guard !isDemo else { return }
        let wanted = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0) })

        for id in tasks.keys where wanted[id]?.monitoringEnabled != true {
            stop(id)
        }
        // Forget state of servers that no longer exist.
        for id in states.keys where wanted[id] == nil {
            states[id] = nil
            configs[id] = nil
        }

        for server in servers {
            configs[server.id] = server // loops always read the freshest config (e.g. updated host key)
            guard server.monitoringEnabled else { continue }
            let identity = Identity(
                host: server.host, port: server.port, username: server.username,
                keyID: server.keyID, interval: Double(max(1, server.monitoringInterval))
            )
            if tasks[server.id] != nil, identities[server.id] == identity { continue }
            start(server.id, identity: identity)
        }
    }

    func stop(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        identities[id] = nil
        if var state = states[id] {
            state.isRefreshing = false
            state.status = .unknown
            state.hostKeyIssue = nil
            state.consecutiveFailures = 0
            state.offlineSince = nil
            states[id] = state
        }
    }

    func stopAll() {
        for id in Array(tasks.keys) { stop(id) }
    }

    /// Restarts the loop so a tick happens right away (also resets the failure back-off).
    func refreshNow(_ id: UUID) {
        guard let identity = identities[id] else { return }
        start(id, identity: identity)
    }

    private func start(_ id: UUID, identity: Identity) {
        tasks[id]?.cancel()
        identities[id] = identity
        tasks[id] = Task { [weak self] in
            await self?.loop(id: id, interval: identity.interval)
        }
    }

    // MARK: Polling loop

    private func loop(id: UUID, interval: TimeInterval) async {
        var counters: RawCounters?
        var tick = 0
        var failures = 0
        let extendedEvery = max(1, Int((Self.extendedPeriod / interval).rounded()))

        while !Task.isCancelled {
            guard let config = configs[id] else { return }
            let started = Date()
            let extended = tick % extendedEvery == 0
            mutate(id) { $0.isRefreshing = true }

            do {
                let command = MetricsScript.command(extended: extended)
                // Background work never raises a host key prompt: an unconfirmed key becomes a status instead.
                let result = try await pool.run(command, on: config, timeout: min(30, interval + 15), interactive: false)
                if Task.isCancelled { return }
                guard result.succeeded else {
                    throw MonitorFailure.scriptFailed(result.combinedOutput)
                }
                let parsed = MetricsParser.parse(result.stdout)
                guard parsed.complete else { throw MonitorFailure.incompleteOutput }

                let made = MetricsParser.makeSample(from: parsed, previous: counters, now: Date())
                counters = made.counters
                failures = 0
                apply(parsed, sample: made.sample, to: id)
            } catch {
                if Task.isCancelled { return }
                failures += 1
                counters = nil // counters may have reset while we were offline
                let reachable = await probe(config.host, config.port)
                if Task.isCancelled { return }
                recordFailure(
                    describe(error), hostReachable: reachable, failures: failures, for: id,
                    hostKeyIssue: Self.hostKeyIssue(for: error)
                )
            }

            tick += 1
            if let config = configs[id], let state = states[id] { onTick?(config, state) }

            let delay = failures == 0
                ? interval
                : min(Self.maxBackoff, max(interval, interval * pow(2, Double(failures - 1))))
            let remaining = delay - Date().timeIntervalSince(started)
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
        }
    }

    private func apply(_ parsed: MetricsParser.Parsed, sample: MetricsSample, to id: UUID) {
        mutate(id) { state in
            state.status = .online
            state.hostKeyIssue = nil
            state.latest = sample
            state.lastUpdate = sample.date
            state.consecutiveFailures = 0
            state.offlineSince = nil
            state.isRefreshing = false

            state.history.append(sample)
            let cutoff = sample.date.addingTimeInterval(-Self.historyWindow)
            state.history.removeAll { $0.date < cutoff }
            if state.history.count > Self.maxHistoryPoints {
                state.history.removeFirst(state.history.count - Self.maxHistoryPoints)
            }

            if let docker = parsed.docker {
                state.dockerAvailability = docker.availability
                state.containers = docker.containers
            }
            if let failed = parsed.failedUnits {
                state.failedUnits = failed
            }
        }
    }

    nonisolated static func hostKeyIssue(for error: Error) -> HostKeyIssue? {
        switch error as? SSHError {
        case .hostKeyUnverifiable: .notConfirmed
        case .hostKeyRejectedEarlier, .hostKeyRejected: .rejected
        default: nil
        }
    }

    private func recordFailure(
        _ reason: String, hostReachable: Bool, failures: Int, for id: UUID, hostKeyIssue: HostKeyIssue? = nil
    ) {
        mutate(id) { state in
            state.hostKeyIssue = hostKeyIssue
            state.status = .offline(reason: reason, hostReachable: hostReachable)
            state.consecutiveFailures = failures
            if state.offlineSince == nil { state.offlineSince = Date() }
            state.isRefreshing = false
        }
    }

    private func mutate(_ id: UUID, _ change: (inout ServerMonitorState) -> Void) {
        var state = states[id] ?? ServerMonitorState()
        change(&state)
        states[id] = state
    }
}

private enum MonitorFailure: LocalizedError {
    case scriptFailed(String)
    case incompleteOutput

    var errorDescription: String? {
        switch self {
        case .scriptFailed(let output): "Сбор метрик завершился с ошибкой\(output.isEmpty ? "" : ": \(output)")"
        case .incompleteOutput: "Сервер вернул неполный ответ"
        }
    }
}
