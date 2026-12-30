import AppKit
@preconcurrency import Citadel
import Foundation
import Network
import NIO
import NIOConcurrencyHelpers
@preconcurrency import NIOSSH
import Observation

enum TunnelError: LocalizedError {
    case portBusy(Int)
    case notConnected
    case bindFailed(String)

    var errorDescription: String? {
        switch self {
        case .portBusy(let port):
            "Порт 127.0.0.1:\(port) уже занят другой программой. Освободите его или выберите другой порт в настройках цепочки."
        case .notConnected:
            "Нет соединения с ingress"
        case .bindFailed(let detail):
            "Не удалось открыть локальный порт: \(detail)"
        }
    }
}

/// Low-level part of the tunnel: a SOCKS port on 127.0.0.1 whose every connection is forwarded over SSH
/// (`direct-tcpip`) to mihomo's SOCKS port on the ingress. Owns one event loop; the SSH connection is pinned to the
/// same loop so both channels of a pair can be glued together without hopping threads.
///
/// `@unchecked Sendable`: mutable state is guarded by `lock`; NIO objects are only touched on `loop`.
final class TunnelEngine: @unchecked Sendable {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let lock = NIOLock()
    private var connection: SSHConnection?
    private var connectionGeneration = 0
    private var serverChannel: Channel?
    private var listenerGeneration = 0
    private var listenerPort = 0
    /// The generation allowed to own the listener and the connection. Only `activate` (from `start`) raises it;
    /// `retire` of the current owner lowers it to none, so a late task of an old generation changes nothing.
    private var activeGeneration = 0
    private var remotePort = 1080
    private var openConnections = 0
    /// Upper bound on simultaneous forwarded connections; extra ones are refused instead of exhausting the server.
    let maxConnections = 256

    deinit {
        try? group.syncShutdownGracefully()
    }

    var activeConnections: Int { lock.withLock { openConnections } }
    var isListening: Bool { lock.withLock { serverChannel != nil } }

    func activate(generation: Int) {
        lock.withLock {
            activeGeneration = generation
        }
    }

    /// Ends the ownership of `generation` if it is still the owner. Compare-and-clear: a newer generation that
    /// `activate` already installed is left alone.
    func retire(generation: Int) {
        lock.withLock {
            if activeGeneration == generation { activeGeneration = 0 }
        }
    }

    func setConnection(_ connection: SSHConnection?, remotePort: Int, generation: Int) {
        lock.withLock {
            guard generation == activeGeneration else { return }
            self.connection = connection
            connectionGeneration = generation
            self.remotePort = remotePort
        }
    }

    func clearConnection(generation: Int) {
        lock.withLock {
            guard connectionGeneration == generation else { return }
            connection = nil
            remotePort = 0
        }
    }

    /// Binds 127.0.0.1:`port`. Only loopback: any process of this user may use the tunnel, nobody else.
    /// A listener that belongs to an older generation is closed first; a bind that completes after the
    /// generation was retired is closed again and reported as cancelled, never as success.
    func listen(port: Int, generation: Int) async throws {
        // Ownership is checked in the same critical section that takes the old listener away: a late call of a
        // retired generation must not close the listener of the current one.
        let (owner, existing, ownedByUs) = lock.withLock { () -> (Bool, Channel?, Bool) in
            guard generation == activeGeneration else { return (false, nil, false) }
            let channel = serverChannel
            if channel != nil && listenerGeneration == generation && listenerPort == port { return (true, nil, true) }
            serverChannel = nil
            return (true, channel, false)
        }
        guard owner else { throw CancellationError() }
        if ownedByUs { return }
        if let existing {
            try? await existing.close().get()
        }
        guard lock.withLock({ generation == activeGeneration }) else { throw CancellationError() }
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { [weak self] inbound in
                guard let self else { return inbound.close() }
                // Finish the initializer immediately so the accepted socket becomes active.
                // A read issued before that is remembered and then never started while autoRead is off.
                // autoRead stays off until the SSH glue is in place, then it is turned back on:
                // one manual read would pass the SOCKS greeting and then sit still for the next packet.
                let starter = TunnelStartReadHandler()
                do {
                    try inbound.pipeline.syncOperations.addHandler(starter)
                } catch {
                    return inbound.eventLoop.makeFailedFuture(error)
                }
                self.beginForward(inbound, starter: starter)
                return inbound.eventLoop.makeSucceededFuture(())
            }
        do {
            let channel = try await bootstrap.bind(host: "127.0.0.1", port: port).get()
            let stale = lock.withLock { () -> Bool in
                guard generation == activeGeneration else { return true }
                serverChannel = channel
                listenerGeneration = generation
                listenerPort = port
                return false
            }
            if stale {
                try? await channel.close().get()
                throw CancellationError()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as IOError where error.errnoCode == EADDRINUSE {
            throw TunnelError.portBusy(port)
        } catch {
            throw TunnelError.bindFailed(describe(error))
        }
    }

    /// Closes the listener and forgets the connection of `generation` only. It never changes the active
    /// generation: that is `activate`/`retire`'s job, so a teardown finishing late cannot undo a newer start.
    func stopListening(generation: Int) async {
        let channel = lock.withLock { () -> Channel? in
            if connectionGeneration == generation {
                connection = nil
                remotePort = 0
            }
            guard let current = serverChannel, listenerGeneration == generation else { return nil }
            serverChannel = nil
            return current
        }
        guard let channel else { return }
        try? await channel.close().get()
    }

    private func beginForward(_ inbound: Channel, starter: TunnelStartReadHandler) {
        let (sshConnection, port, admitted) = lock.withLock { () -> (SSHConnection?, Int, Bool) in
            guard openConnections < maxConnections else { return (self.connection, self.remotePort, false) }
            openConnections += 1
            return (self.connection, self.remotePort, true)
        }
        guard admitted else {
            inbound.close(promise: nil)
            return
        }
        inbound.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.openConnections -= 1 }
        }
        // Fail closed: while the SSH link is down, connections are refused rather than sent around the chain.
        guard let connection = sshConnection, connection.isConnected else {
            inbound.close(promise: nil)
            return
        }

        let originator = inbound.remoteAddress ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))
        guard let originator else {
            inbound.close(promise: nil)
            return
        }
        let target = SSHChannelType.DirectTCPIP(targetHost: "127.0.0.1", targetPort: port, originatorAddress: originator)

        inbound.eventLoop.makeFutureWithTask {
            _ = try await connection.client.createDirectTCPIPChannel(using: target) { remote in
                // Runs on the SSH channel's loop when it is created. The glue needs both channels on one loop, which
                // holds because the SSH connection was opened on `group` (one thread) together with the listener.
                guard inbound.eventLoop.inEventLoop else {
                    return remote.eventLoop.makeFailedFuture(TunnelError.notConnected)
                }
                let (local, forwarded) = TunnelGlueHandler.matchedPair()
                do {
                    try remote.pipeline.syncOperations.addHandler(forwarded)
                    try inbound.pipeline.syncOperations.addHandler(local)
                } catch {
                    return remote.eventLoop.makeFailedFuture(error)
                }
                starter.arm(inbound)
                return remote.eventLoop.makeSucceededVoidFuture()
            }
        }.whenFailure { _ in
            inbound.close(promise: nil)
        }
    }
}

/// Starts reading an accepted tunnel connection only after the socket is active and the SSH glue is in place.
/// `ServerBootstrap` activates the child after the initializer returns. With `autoRead` off, a `read` issued
/// before activation is stored and then ignored when the channel becomes active, so the peer's bytes stay
/// unread until it closes. A single later `read` delivers the SOCKS greeting and then stops: with `autoRead`
/// still off nothing asks for the CONNECT that follows.
private final class TunnelStartReadHandler: ChannelInboundHandler {
    typealias InboundIn = NIOAny

    private var glueReady = false

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        if glueReady { beginReading(context.channel) }
    }

    func arm(_ channel: Channel) {
        let start = {
            self.glueReady = true
            if channel.isActive { self.beginReading(channel) }
        }
        if channel.eventLoop.inEventLoop {
            start()
        } else {
            channel.eventLoop.execute(start)
        }
    }

    private func beginReading(_ channel: Channel) {
        // Setting autoRead to true re-registers the socket. The extra read covers bytes already buffered.
        channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in
            if channel.isActive { channel.read() }
        }
    }
}

/// The chain tunnel as the app sees it: keeps the local SOCKS port for Surge open, holds a dedicated SSH connection
/// to the ingress, checks it every 15 s and reconnects after errors, sleep and network changes.
@MainActor
@Observable
final class TunnelService {
    enum State: Equatable {
        case stopped
        case connecting
        case up(latencyMS: Int)
        case reconnecting(String)
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .stopped, .failed: false
            default: true
            }
        }

        var isUp: Bool {
            if case .up = self { return true }
            return false
        }

        var title: String {
            switch self {
            case .stopped: "Выключен"
            case .connecting: "Подключение…"
            case .up(let ms): "Работает · \(ms) мс"
            case .reconnecting: "Переподключение…"
            case .failed: "Ошибка"
            }
        }
    }

    /// `.app`: the tunnel lives in this process and stops with it. `.service`: a LaunchAgent holds the tunnel and
    /// outlives the app; this object only installs it and watches the local port.
    enum Mode: Equatable, Sendable {
        case app
        case service
    }

    /// Result of the last end-to-end probe through the local port. Only meaningful while the tunnel is up.
    enum TrafficState: Equatable {
        case unknown
        case ok(ip: String, latencyMS: Int, at: Date)
        case failed(TrafficProbe.Failure)
    }

    private(set) var state: State = .stopped
    private(set) var traffic: TrafficState = .unknown
    private(set) var networkAvailable = true
    private(set) var activeConnections = 0
    private(set) var localPort = 1080
    private(set) var chainID: UUID?
    /// Why «Работать как служба» could not be turned on. nil when the switch is off or the service can run.
    private(set) var serviceNotice: String?
    /// What the running tunnel was started with. A metadata-only edit leaves it unchanged.
    private(set) var fingerprint: TunnelFingerprint?
    @ObservationIgnored var onStateChange: (@MainActor (State) -> Void)?
    /// Bumped on every start and stop. A callback from an older generation must not change the new state.
    @ObservationIgnored private var generation = 0

    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let engine = TunnelEngine()
    @ObservationIgnored private var supervisor: Task<Void, Never>?
    @ObservationIgnored private var kicker = TunnelKicker()
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var statsTimer: Timer?
    @ObservationIgnored private let agent = TunnelAgent()
    @ObservationIgnored private var agentQueue: Task<Void, Never>?
    @ObservationIgnored private var serviceActive = false
    @ObservationIgnored private var trafficTask: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var probeID: UInt64 = 0
    /// Grows every time the tunnel stops being up (reconnect, stop, network loss): a probe started before
    /// the interruption measured another session and is dropped even inside one generation.
    @ObservationIgnored private var probeEpoch: UInt64 = 0

    func setServiceNotice(_ text: String?) {
        serviceNotice = text
    }

    static let healthInterval: TimeInterval = 15
    static let trafficInterval: TimeInterval = 60
    static let serviceInstalledMessage = "служба туннеля уже установлена (LaunchAgent). Выключите «Работать как служба», прежде чем запускать туннель внутри приложения: два листенера на одном порту дают неясную картину."

    /// `false` in demo mode and under tests: the LaunchAgent of the real app must not be touched from there.
    @ObservationIgnored private let managesAgent: Bool

    init(pool: SSHConnectionPool, managesAgent: Bool = true) {
        self.pool = pool
        self.managesAgent = managesAgent
    }

    /// The LaunchAgent outlives the app, so after a relaunch only its plist tells that the service exists.
    var isServiceInstalled: Bool {
        managesAgent && FileManager.default.fileExists(atPath: TunnelAgentPaths.plist.path(percentEncoded: false))
    }

    /// Starts (or restarts) the tunnel to `ingress`; `remotePort` is mihomo's SOCKS port there.
    /// `adoptInstalled`: watch the service left running by an earlier app session instead of reinstalling it.
    /// The same transport fingerprint while the tunnel is already running is a no-op.
    func start(
        chainID: UUID, ingress: ServerConfig, localPort: Int, remotePort: Int, mode: Mode = .app, adoptInstalled: Bool = false
    ) {
        let next = TunnelFingerprint(chainID: chainID, ingress: ingress, localPort: localPort, remotePort: remotePort, mode: mode)
        if !adoptInstalled, fingerprint == next, state.isRunning { return }
        if adoptInstalled { teardown(previousGeneration: generation) } else { stop() }
        generation += 1
        let gen = generation
        engine.activate(generation: gen)
        fingerprint = next
        self.chainID = chainID
        self.localPort = localPort
        setState(.connecting)

        let kicker = TunnelKicker()
        self.kicker = kicker
        observeSystemEvents()
        trafficTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.trafficInterval))
                guard !Task.isCancelled, let self else { return }
                await self.probeTraffic()
            }
        }
        if mode == .service {
            startService(
                ingress: ingress, localPort: localPort, remotePort: remotePort, kicker: kicker, adoptInstalled: adoptInstalled, generation: gen
            )
            return
        }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.activeConnections = self?.engine.activeConnections ?? 0 }
        }

        let engine = engine
        let pool = pool
        supervisor = Task { [weak self] in
            await self?.stopTask?.value
            await self?.agentQueue?.value
            guard !Task.isCancelled else { return }
            if FileManager.default.fileExists(atPath: TunnelAgentPaths.plist.path(percentEncoded: false)) {
                self?.setState(.failed(Self.serviceInstalledMessage), generation: gen)
                return
            }
            let foreign = await ListenerInspector.listenerPIDs(port: localPort)
            // Switched off (or restarted) meanwhile: opening the port now would leave a listener nobody owns.
            guard !Task.isCancelled else { return }
            if !foreign.isEmpty {
                self?.setState(.failed("порт \(localPort) занят процессом \(foreign.map { String($0) }.joined(separator: ", ")) — не встроенным туннелем и не службой"), generation: gen)
                return
            }
            do {
                try await engine.listen(port: localPort, generation: gen)
            } catch {
                self?.setState(.failed(describe(error)), generation: gen)
                return
            }
            await Self.supervise(engine: engine, pool: pool, ingress: ingress, remotePort: remotePort, generation: gen, kicker: kicker) { @MainActor state in
                self?.setState(state, generation: gen)
            }
        }
    }

    private func startService(
        ingress: ServerConfig, localPort: Int, remotePort: Int, kicker: TunnelKicker, adoptInstalled: Bool, generation gen: Int
    ) {
        serviceActive = true
        if adoptInstalled {
            watchService(localPort: localPort, kicker: kicker, installing: nil, generation: gen)
            return
        }
        let spec: TunnelAgentSpec
        do {
            spec = try TunnelAgentSpec(
                ingress: ingress, localPort: localPort, remotePort: remotePort, agentSocket: SSHAgentClient.defaultSocketPath()
            )
        } catch {
            setState(.failed(describe(error)), generation: gen)
            return
        }
        let agent = agent
        let installing = enqueueAgent { () async -> String? in
            do {
                try await agent.install(spec)
                return nil
            } catch {
                return describe(error)
            }
        }
        watchService(localPort: localPort, kicker: kicker, installing: installing, generation: gen)
    }

    /// Follows the local port once the service is installed (`installing` is nil when it already was).
    private func watchService(localPort: Int, kicker: TunnelKicker, installing: Task<String?, Never>?, generation gen: Int) {
        supervisor = Task { [weak self] in
            if let failure = await installing?.value {
                guard !Task.isCancelled else { return }
                self?.setState(.failed(failure), generation: gen)
                return
            }
            while !Task.isCancelled {
                let started = Date()
                let owner = await ListenerInspector.owner(port: localPort)
                guard !Task.isCancelled else { break }
                switch owner {
                case .service:
                    let listening = await TunnelProbe.isListening(port: localPort)
                    if listening {
                        self?.setState(.up(latencyMS: Int(Date().timeIntervalSince(started) * 1000)), generation: gen)
                    } else {
                        self?.setState(.reconnecting("служба записана как владелец порта, но не принимает соединения"), generation: gen)
                    }
                case .none:
                    self?.setState(.reconnecting("служба не слушает 127.0.0.1:\(localPort)"), generation: gen)
                case .serviceNotRunning(let pids):
                    self?.setState(.reconnecting("служба не запущена, порт занят процессом \(pids.map { String($0) }.joined(separator: ", "))"), generation: gen)
                case .foreign(let pids):
                    self?.setState(.failed("порт \(localPort) занят чужим процессом \(pids.map { String($0) }.joined(separator: ", ")), служба его не получила"), generation: gen)
                }
                await kicker.wait(seconds: Self.healthInterval)
            }
        }
    }

    /// Runs agent operations one after another in call order: a stop right after a start must not race the install.
    private func enqueueAgent<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> Task<T, Never> {
        let previous = agentQueue
        let task = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        agentQueue = Task { _ = await task.value }
        return task
    }

    private func setState(_ new: State, generation gen: Int? = nil) {
        if let gen, gen != generation { return }
        let effective: State
        if !networkAvailable {
            switch new {
            case .reconnecting, .failed:
                effective = .connecting
            default:
                effective = new
            }
        } else {
            effective = new
        }
        let wasUp = state.isUp
        state = effective
        // A result measured before the interruption says nothing about the restored tunnel.
        if !effective.isUp {
            traffic = .unknown
            if wasUp { probeEpoch &+= 1 }
        }
        onStateChange?(effective)
    }

    /// Sends one probe through the chain now. Ignored while the tunnel is not up; a result that arrives after the
    /// tunnel went down is dropped.
    func probeTraffic() async {
        guard state.isUp else { return }
        guard TrafficProbe.isEnabled else {
            traffic = .unknown
            return
        }
        let gen = generation
        guard let expected = fingerprint else { return }
        probeID += 1
        let currentProbe = probeID
        let epoch = probeEpoch
        let port = localPort
        let outcome: TrafficState
        do {
            let result = try await TrafficProbe.run(socksPort: port)
            outcome = .ok(ip: result.ip, latencyMS: result.latencyMS, at: .now)
        } catch {
            outcome = .failed(TrafficProbe.failure(for: error))
        }
        guard state.isUp, generation == gen, fingerprint == expected, probeID == currentProbe, probeEpoch == epoch,
              TrafficProbe.isEnabled else { return }
        traffic = outcome
    }

    /// Stops the tunnel and removes the LaunchAgent, including one installed by an earlier app session.
    func stop() {
        let previous = generation
        if serviceActive || isServiceInstalled {
            serviceActive = false
            let agent = agent
            _ = enqueueAgent { () async -> Void in await agent.remove() }
        }
        fingerprint = nil
        generation += 1
        teardown(previousGeneration: previous)
    }

    /// Launch with no chain: an installed agent is reported, and the tunnel is not called up just because a port answers.
    func reconcileWithoutChain() {
        guard isServiceInstalled else { return }
        setState(.reconnecting("служба туннеля установлена, но цепочки нет: работа туннеля не подтверждена"))
    }

    /// Everything this process holds; an installed service keeps running.
    private func teardown(previousGeneration: Int? = nil) {
        let owned = previousGeneration ?? generation
        supervisor?.cancel()
        supervisor = nil
        trafficTask?.cancel()
        trafficTask = nil
        traffic = .unknown
        let kicker = kicker
        Task { await kicker.kick() } // wake a sleeping supervisor so it sees the cancellation
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        statsTimer?.invalidate()
        statsTimer = nil
        // Ownership ends now, synchronously: a late bind or setConnection of this generation is refused from here
        // on. The sockets themselves close in the background, and the next start waits for that.
        engine.retire(generation: owned)
        let previousStop = stopTask
        stopTask = Task { [engine] in
            await previousStop?.value
            await engine.stopListening(generation: owned)
        }
        probeEpoch &+= 1
        setState(.stopped)
        activeConnections = 0
    }

    /// Check now instead of waiting for the next tick (after wake-up or a network change).
    func checkNow() {
        let kicker = kicker
        Task { await kicker.kick() }
    }

    private func observeSystemEvents() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkNow() }
        }
        let monitor = NWPathMonitor()
        let monitorGeneration = generation
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, self.generation == monitorGeneration else { return }
                self.networkAvailable = (path.status == .satisfied)
                if path.status == .satisfied {
                    self.checkNow()
                } else if self.state.isRunning {
                    self.setState(.connecting)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.feerichnii.VPSManager.tunnel.path"))
        pathMonitor = monitor
    }

    /// Connect → serve → health-check loop. Returns only when cancelled.
    private nonisolated static func supervise(
        engine: TunnelEngine,
        pool: SSHConnectionPool,
        ingress: ServerConfig,
        remotePort: Int,
        generation: Int,
        kicker: TunnelKicker,
        report: @escaping @MainActor @Sendable (State) -> Void
    ) async {
        var backoff: TimeInterval = 1
        while !Task.isCancelled {
            let connection: SSHConnection
            do {
                connection = try await pool.dedicatedConnection(for: ingress, eventLoopGroup: engine.group)
            } catch {
                if Task.isCancelled { break }
                await report(.reconnecting(describe(error)))
                await kicker.wait(seconds: backoff)
                backoff = min(backoff * 2, 30)
                continue
            }
            if Task.isCancelled {
                await connection.close()
                break
            }
            engine.setConnection(connection, remotePort: remotePort, generation: generation)
            backoff = 1

            // Health loop on this connection.
            var failure: String?
            while !Task.isCancelled {
                let started = Date()
                do {
                    let result = try await connection.run("true", timeout: 10)
                    guard result.succeeded else {
                        failure = result.combinedOutput
                        break
                    }
                    await report(.up(latencyMS: Int(Date().timeIntervalSince(started) * 1000)))
                } catch {
                    failure = describe(error)
                    break
                }
                await kicker.wait(seconds: healthInterval)
                if !connection.isConnected {
                    failure = "соединение закрыто"
                    break
                }
            }
            engine.clearConnection(generation: generation)
            await connection.close()
            if Task.isCancelled { break }
            await report(.reconnecting(failure ?? "соединение потеряно"))
        }
    }
}

/// Transport identity of a tunnel. Display name and monitoring settings are not part of it.
struct TunnelFingerprint: Equatable, Sendable {
    let chainID: UUID
    let host: String
    let port: Int
    let username: String
    let hostKey: String?
    let keyID: UUID?
    let agentKeyFingerprint: String?
    let compatibilityMode: Bool
    let localPort: Int
    let remotePort: Int
    let mode: TunnelService.Mode

    init(chainID: UUID, ingress: ServerConfig, localPort: Int, remotePort: Int, mode: TunnelService.Mode) {
        self.chainID = chainID
        host = ingress.host
        port = ingress.port
        username = ingress.username
        hostKey = ingress.hostKey
        keyID = ingress.keyID
        agentKeyFingerprint = ingress.agentKeyFingerprint
        compatibilityMode = ingress.compatibilityMode
        self.localPort = localPort
        self.remotePort = remotePort
        self.mode = mode
    }
}

/// Lets the supervisor sleep between health checks and be woken early (wake from sleep, network change, stop).
actor TunnelKicker {
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Never>)?
    private var pending = false

    func kick() {
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume()
        } else {
            pending = true
        }
    }

    func wait(seconds: TimeInterval) async {
        if pending {
            pending = false
            return
        }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiter = (id, continuation)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                await self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume()
    }
}
