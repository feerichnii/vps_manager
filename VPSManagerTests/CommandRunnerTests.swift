import SwiftData
import XCTest
@testable import VPSManager

@MainActor
final class CommandRunnerTests: XCTestCase {
    nonisolated(unsafe) private var sshd: LocalSSHD!
    nonisolated(unsafe) private var logRoot: URL!
    private let user = NSUserName()

    override func setUpWithError() throws {
        sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        logRoot = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-cmdlogs-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        sshd?.stop()
        if let logRoot { try? FileManager.default.removeItem(at: logRoot) }
    }

    private func server(_ name: String) throws -> ServerConfig {
        ServerConfig(
            id: UUID(), name: name, host: "127.0.0.1", port: sshd.port, username: user,
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10
        )
    }

    func testRunsOnMultipleServersAndLogsEachRun() async throws {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let store = LogStore(root: logRoot)
        let runner = CommandRunner(pool: pool, logStore: store)
        let a = try server("Alpha")
        let b = try server("Beta")

        await runner.run("echo out-$((6*7)); echo err >&2; exit 4", on: [a, b], timeout: 20)

        XCTAssertFalse(runner.isRunning)
        XCTAssertEqual(runner.items.count, 2)
        for item in runner.items {
            guard case .finished(let result) = item.state else { return XCTFail("not finished: \(item.state)") }
            XCTAssertEqual(result.exitCode, 4)
            XCTAssertTrue(result.stdout.contains("out-42"))
            XCTAssertTrue(result.stderr.contains("err"))
            let url = try XCTUnwrap(item.logURL)
            let log = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(log.contains("# Команда:"))
            XCTAssertTrue(log.contains("out-42"))
            XCTAssertTrue(log.contains("[stderr] err"))
            XCTAssertTrue(log.contains("# Код возврата: 4"))
        }
        XCTAssertEqual(store.list(for: a).filter { $0.kind == .command }.count, 1)
        XCTAssertEqual(store.list(for: b).filter { $0.kind == .command }.count, 1)
        await pool.disconnectAll()
    }

    func testFailureOnOneServerDoesNotBreakOthers() async throws {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let runner = CommandRunner(pool: pool, logStore: LogStore(root: logRoot))
        let good = try server("Good")
        var bad = try server("Bad")
        bad = ServerConfig(
            id: bad.id, name: bad.name, host: "127.0.0.1", port: 1, username: user,
            keyID: bad.keyID, hostKey: bad.hostKey, monitoringEnabled: false, monitoringInterval: 10
        )

        await runner.run("echo ok", on: [good, bad], timeout: 20)

        let byName = Dictionary(uniqueKeysWithValues: runner.items.map { ($0.server.name, $0) })
        if case .finished(let result) = byName["Good"]!.state {
            XCTAssertTrue(result.stdout.contains("ok"))
        } else {
            XCTFail("Good server should succeed")
        }
        if case .failed(let message) = byName["Bad"]!.state {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Bad server should fail")
        }
        XCTAssertNotNil(byName["Bad"]!.logURL, "failures are logged too")
        await pool.disconnectAll()
    }

    func testSeederInsertsOnceOnly() throws {
        let container = try ModelContainer(
            for: CommandSnippet.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let defaults = UserDefaults(suiteName: "vpsm-test-\(UUID().uuidString)")!
        SnippetSeeder.seedIfNeeded(context: container.mainContext, defaults: defaults)
        let count = try container.mainContext.fetchCount(FetchDescriptor<CommandSnippet>())
        XCTAssertEqual(count, SnippetSeeder.defaults.count)

        // User deletes everything; a second launch must not bring them back.
        try container.mainContext.delete(model: CommandSnippet.self)
        SnippetSeeder.seedIfNeeded(context: container.mainContext, defaults: defaults)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<CommandSnippet>()), 0)
    }
}
