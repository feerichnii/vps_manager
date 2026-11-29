import AppKit
@preconcurrency import Citadel
import Foundation
import NIOCore
import NIOSSH
import Observation
import SwiftTerm

/// Bridges SwiftTerm's delegate callbacks to the session without actor-isolation gymnastics.
final class TerminalDelegateAdapter: NSObject, TerminalViewDelegate {
    /// Called with bytes typed by the user (ordered; safe to call from the main thread).
    var onInput: ((Data) -> Void)?
    var onResize: ((Int, Int) -> Void)?
    var onTitle: ((String) -> Void)?

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        onResize?(newCols, newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        onTitle?(title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onInput?(Data(data))
    }

    func scrolled(source: TerminalView, position: Double) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let string = String(data: content, encoding: .utf8) else { return }
        copyToClipboard(string)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) {
            NSWorkspace.shared.open(url)
        }
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// One interactive shell on a server: SSH PTY channel <-> SwiftTerm view, with logging.
@MainActor
@Observable
final class TerminalSession: Identifiable {
    enum State: Equatable {
        case connecting
        case connected
        case closed(String?)
    }

    nonisolated let id = UUID()
    @ObservationIgnored private let serverProvider: @MainActor () -> ServerConfig
    /// Always the current configuration (the key or name may change while the session is open).
    var server: ServerConfig { serverProvider() }
    private(set) var state: State = .connecting
    private(set) var title: String
    private(set) var logURL: URL?
    private(set) var isLoggingPaused = false

    @ObservationIgnored let terminalView: TerminalView
    @ObservationIgnored private let adapter = TerminalDelegateAdapter()
    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let logStore: LogStore
    @ObservationIgnored private var logger: SessionLogger?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var inputContinuation: AsyncStream<Data>.Continuation?
    @ObservationIgnored private var writer: TTYStdinWriter?
    @ObservationIgnored private var size: (cols: Int, rows: Int) = (80, 24)

    init(serverProvider: @escaping @MainActor () -> ServerConfig, number: Int, pool: SSHConnectionPool, logStore: LogStore) {
        self.serverProvider = serverProvider
        self.pool = pool
        self.logStore = logStore
        self.title = "Терминал \(number)"

        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        view.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.terminalDelegate = adapter
        view.optionAsMetaKey = true
        self.terminalView = view

        adapter.onResize = { [weak self] cols, rows in
            MainActor.assumeIsolated { self?.handleResize(cols: cols, rows: rows) }
        }
        adapter.onTitle = { [weak self] title in
            MainActor.assumeIsolated { if !title.isEmpty { self?.title = title } }
        }
    }

    // MARK: Lifecycle

    func start() {
        runTask?.cancel()
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        inputContinuation = continuation
        adapter.onInput = { data in continuation.yield(data) }
        state = .connecting
        runTask = Task { [weak self] in
            await self?.run(input: stream)
        }
    }

    /// Types text into the remote shell as if the user had entered it.
    func sendInput(_ text: String) {
        inputContinuation?.yield(Data(text.utf8))
    }

    func restart() {
        terminalView.feed(text: "\r\n")
        start()
    }

    func close() {
        runTask?.cancel()
        runTask = nil
        inputContinuation?.finish()
        inputContinuation = nil
    }

    var isActive: Bool {
        switch state {
        case .connecting, .connected: true
        case .closed: false
        }
    }

    /// Pauses or resumes writing this session's log (the terminal itself is unaffected).
    func setLoggingPaused(_ paused: Bool) {
        isLoggingPaused = paused
        logger?.setPaused(paused)
    }

    // MARK: Session

    private func run(input: AsyncStream<Data>) async {
        banner("Подключение к \(server.address)…")
        var closeReason = "закрыта пользователем"
        do {
            let connection = try await pool.connection(for: server)

            // Logging may be switched off globally or for this server: then no file is created at all.
            var logger: SessionLogger?
            if logStore.isLogging(for: server) {
                let settings = logStore.settings()
                let url = logStore.newLogURL(for: server, kind: .session)
                logger = SessionLogger(
                    url: url,
                    header: [
                        "Сервер: \(server.name) (\(server.address))",
                        "Сессия начата: \(Date().formatted(date: .complete, time: .standard))",
                    ],
                    maskSecrets: settings.maskSecrets,
                    maxBytes: settings.maxBytesPerServer
                )
                logger?.setPaused(isLoggingPaused)
                self.logURL = url
            }
            self.logger = logger

            let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: "xterm-256color",
                terminalCharacterWidth: size.cols,
                terminalRowHeight: size.rows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:])
            )

            state = .connected
            let sessionLogger = logger
            try await connection.client.withPTY(request) { @Sendable [weak self] rawInbound, rawOutbound in
                guard let self else { return }
                let inbound = UncheckedSendable(rawInbound)
                let outbound = UncheckedSendable(rawOutbound)
                // The view may have been resized while connecting: sync the remote PTY once.
                let current = await MainActor.run { () -> (Int, Int) in
                    self.writer = outbound.value
                    return (self.size.cols, self.size.rows)
                }
                try? await outbound.value.changeSize(cols: current.0, rows: current.1, pixelWidth: 0, pixelHeight: 0)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await chunk in inbound.value {
                            switch chunk {
                            case .stdout(let buffer), .stderr(let buffer):
                                let data = Data(buffer.readableBytesView)
                                sessionLogger?.write(output: data)
                                await MainActor.run { self.terminalView.feed(byteArray: ArraySlice(data)) }
                            }
                        }
                    }
                    group.addTask {
                        for await data in input {
                            try await outbound.value.write(ByteBuffer(bytes: data))
                        }
                    }
                    // Whichever side finishes first (remote exit or local close) ends the session.
                    _ = try await group.next()
                    group.cancelAll()
                }
            }
            closeReason = Task.isCancelled ? "закрыта пользователем" : "соединение закрыто сервером"
        } catch {
            if Task.isCancelled {
                closeReason = "закрыта пользователем"
            } else {
                closeReason = describe(error)
                banner("Ошибка: \(closeReason)", error: true)
                logger?.note("Ошибка: \(closeReason)")
            }
        }

        writer = nil
        logger?.close(reason: closeReason)
        logger = nil
        if !Task.isCancelled {
            banner("Сессия завершена: \(closeReason)")
        }
        state = .closed(closeReason)
    }

    // MARK: Helpers

    private func handleResize(cols: Int, rows: Int) {
        size = (cols, rows)
        guard let writer else { return }
        Task { try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0) }
    }

    private func banner(_ text: String, error: Bool = false) {
        let color = error ? "31" : "2"
        terminalView.feed(text: "\r\n\u{1b}[\(color)m\(text)\u{1b}[0m\r\n")
    }
}


/// Carries a Citadel stream object into the two child tasks of a session (one only reads, one only writes).
/// `@unchecked Sendable`: the underlying NIO channel handlers are thread-safe, and each object is used by exactly
/// one of the child tasks; the library just does not declare its types `Sendable`.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
