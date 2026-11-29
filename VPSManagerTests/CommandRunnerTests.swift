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

    // MARK: Concurrency limit, cancellation, canary

    private func makePool() -> SSHConnectionPool {
        SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
    }

    func testConcurrencyLimitIsRespectedAndReached() async throws {
        let pool = makePool()
        let runner = CommandRunner(pool: pool, logStore: LogStore(root: logRoot), maxConcurrent: 2)
        let marker = logRoot.appendingPathComponent("marks-\(UUID().uuidString).txt")
        try FileManager.default.createDirectory(at: logRoot, withIntermediateDirectories: true)
        let servers = try (0..<5).map { try server("S\($0)") }

        await runner.run("echo start >> '\(marker.path)'; sleep 0.6; echo end >> '\(marker.path)'", on: servers, timeout: 30)

        for item in runner.items {
            guard case .finished(let result) = item.state else { return XCTFail("not finished: \(item.state)") }
            XCTAssertTrue(result.succeeded)
        }
        var running = 0, peak = 0
        for line in try String(contentsOf: marker, encoding: .utf8).split(separator: "\n") {
            running += line == "start" ? 1 : -1
            peak = max(peak, running)
        }
        XCTAssertEqual(peak, 2, "exactly the configured number of servers may run at once")
        await pool.disconnectAll()
    }

    func testCancelAllStopsRunningAndQueuedServers() async throws {
        let pool = makePool()
        let runner = CommandRunner(pool: pool, logStore: LogStore(root: logRoot), maxConcurrent: 2)
        let servers = try (0..<4).map { try server("C\($0)") }

        let started = Date()
        let run = Task { await runner.run("sleep 30", on: servers, timeout: 60) }
        try await Task.sleep(for: .milliseconds(1500))
        runner.cancelAll()
        await run.value

        XCTAssertLessThan(Date().timeIntervalSince(started), 12, "cancelling must not wait for the 30 s command")
        XCTAssertFalse(runner.isRunning)
        for item in runner.items {
            guard case .cancelled = item.state else { return XCTFail("\(item.server.name): \(item.state)") }
        }
        await pool.disconnectAll()
    }

    func testCancellingOneServerLeavesOthersRunning() async throws {
        let pool = makePool()
        let runner = CommandRunner(pool: pool, logStore: LogStore(root: logRoot))
        let slow = try server("Slow")
        let quick = try server("Quick")

        let both = Task { await runner.run("sleep 20", on: [slow, quick], timeout: 60) }
        try await Task.sleep(for: .milliseconds(1500))
        let slowID = try XCTUnwrap(runner.items.first { $0.server.name == "Slow" }?.id)
        runner.cancel(slowID)
        try await Task.sleep(for: .milliseconds(500))
        guard case .cancelled = runner.items.first(where: { $0.id == slowID })!.state else {
            runner.cancelAll(); await both.value
            return XCTFail("the cancelled server must be marked cancelled")
        }
        XCTAssertTrue(runner.isRunning, "the other server is still running")
        runner.cancelAll()
        await both.value
        await pool.disconnectAll()
    }

    func testCanaryFailureSkipsTheRest() async throws {
        let pool = makePool()
        let store = LogStore(root: logRoot)
        let runner = CommandRunner(pool: pool, logStore: store)
        let first = try server("First")
        let second = try server("Second")

        await runner.run("exit 3", on: [first, second], timeout: 20, mode: .canaryFirst)

        guard case .finished(let result) = runner.items[0].state else { return XCTFail("canary must run") }
        XCTAssertEqual(result.exitCode, 3)
        guard case .skipped = runner.items[1].state else { return XCTFail("second must be skipped: \(runner.items[1].state)") }
        XCTAssertTrue(store.list(for: second).isEmpty, "a skipped server produces no log")
        await pool.disconnectAll()
    }

    func testCanarySuccessContinuesOnTheRest() async throws {
        let pool = makePool()
        let runner = CommandRunner(pool: pool, logStore: LogStore(root: logRoot))
        let servers = try (0..<3).map { try server("K\($0)") }

        await runner.run("echo fine", on: servers, timeout: 20, mode: .canaryFirst)

        for item in runner.items {
            guard case .finished(let result) = item.state else { return XCTFail("\(item.server.name): \(item.state)") }
            XCTAssertTrue(result.stdout.contains("fine"))
        }
        await pool.disconnectAll()
    }

    func testDangerousCommandDetection() {
        let dangerous = [
            "rm -rf /var/www", "sudo rm -fr /tmp/x", "rm -r --force /srv", "reboot", "sudo shutdown -h now",
            "mkfs.ext4 /dev/sdb1", "dd if=/dev/zero of=/dev/sda", "systemctl stop sshd", "systemctl disable ssh",
            "iptables -F", "iptables -t nat --flush", ":(){ :|:& };:",
        ]
        for command in dangerous {
            XCTAssertFalse(DangerousCommand.reasons(in: command).isEmpty, "should flag: \(command)")
        }
        let harmless = [
            "ls -la", "rm old.log", "uptime", "systemctl restart nginx", "docker ps", "df -h",
            "iptables -L", "echo done", "journalctl -u sshd -n 50", "rm -f /tmp/lock",
        ]
        for command in harmless {
            XCTAssertTrue(DangerousCommand.reasons(in: command).isEmpty, "should not flag: \(command)")
        }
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
