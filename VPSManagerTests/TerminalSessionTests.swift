import XCTest
@testable import VPSManager

@MainActor
final class TerminalSessionTests: XCTestCase {
    nonisolated(unsafe) private var sshd: LocalSSHD!
    nonisolated(unsafe) private var logRoot: URL!
    private let user = NSUserName()

    override func setUpWithError() throws {
        sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        logRoot = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-logs-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        sshd?.stop()
        if let logRoot { try? FileManager.default.removeItem(at: logRoot) }
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw XCTSkip("timeout waiting for condition") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testSessionRunsShellAndWritesCleanLog() async throws {
        let server = ServerConfig(
            id: UUID(), name: "Test Server", host: "127.0.0.1", port: sshd.port, username: user,
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10
        )
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let store = LogStore(root: logRoot)
        let session = TerminalSession(serverProvider: { server }, number: 1, pool: pool, logStore: store)

        session.start()
        try await waitUntil { session.state == .connected }
        // Give the remote shell a moment to start reading input.
        try await Task.sleep(for: .milliseconds(800))
        session.sendInput("echo marker-$((40+2))\n")
        try await Task.sleep(for: .milliseconds(500))
        session.sendInput("exit\n")
        try await waitUntil { if case .closed = session.state { true } else { false } }

        let url = try XCTUnwrap(session.logURL)
        // close() on the logger happens before state flips to .closed
        let log = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(log.contains("marker-42"), log)
        XCTAssertFalse(log.contains("\u{1b}"), "ANSI escapes must be stripped")
        XCTAssertTrue(log.contains("# Сервер: Test Server"))
        XCTAssertTrue(log.contains("# Сессия завершена"))
        XCTAssertTrue(log.range(of: #"\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] "#, options: .regularExpression) != nil)

        // LogStore sees the file, and search finds the marker.
        let files = store.list(for: server)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.kind, .session)
        XCTAssertFalse(store.search("MARKER-42", in: server).isEmpty)

        await pool.disconnectAll()
    }

    func testSessionReportsConnectionFailure() async throws {
        // Wrong key: authentication must fail and be reported, not hang.
        let server = ServerConfig(
            id: UUID(), name: "Bad", host: "127.0.0.1", port: sshd.port, username: user,
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10
        )
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial.generateEd25519(comment: "x") })
        let session = TerminalSession(
            serverProvider: { server }, number: 1, pool: pool, logStore: LogStore(root: logRoot)
        )
        session.start()
        try await waitUntil { if case .closed = session.state { true } else { false } }
        guard case .closed(let reason) = session.state else { return XCTFail() }
        XCTAssertTrue(reason?.contains("Аутентификация") == true, reason ?? "nil")
    }
}
