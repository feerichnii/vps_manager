import XCTest
@testable import VPSManager

final class MetricsParserTests: XCTestCase {
    private let linuxOutput = """
    @@STAT
    cpu  1000 0 500 8000 500 0 0 0 0 0
    @@LOADAVG
    0.52 0.31 0.20 1/234 5678
    @@MEMINFO
    MemTotal:        2048000 kB
    MemFree:          100000 kB
    MemAvailable:     548000 kB
    Buffers:           50000 kB
    Cached:           300000 kB
    SwapTotal:       1000000 kB
    SwapFree:         750000 kB
    @@UPTIME
    93784.55 180000.10
    @@NET
    Inter-|   Receive                                                |  Transmit
     face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        lo:  999999    100    0    0    0     0          0         0   999999    100    0    0    0     0       0          0
      eth0: 1000000   2000    0    0    0     0          0         0  5000000   3000    0    0    0     0       0          0
     veth1:  777777     10    0    0    0     0          0         0   777777     10    0    0    0     0       0          0
    docker0:  555555     10    0    0    0     0          0         0   555555     10    0    0    0     0       0          0
    @@DF
    Filesystem       1-blocks        Used   Available Capacity Mounted on
    /dev/vda1     50000000000 20000000000 30000000000      40% /
    /dev/vda1     50000000000 20000000000 30000000000      40% /var/lib/docker/plugins
    /dev/vdb1     10000000000  9500000000   500000000      95% /mnt/data disk
    /dev/loop3        1000000     1000000           0     100% /snap/core/1
    @@DOCKER
    {"ID":"abc123","Image":"nginx:latest","Names":"web","State":"running","Status":"Up 2 hours"}
    {"ID":"def456","Image":"redis","Names":"cache","State":"exited","Status":"Exited (1) 5 minutes ago"}
    @@FAILED
    nginx.service loaded failed failed A high performance web server
    ● backup.service loaded failed failed Nightly backup
    @@END
    """

    func testParsesLinuxOutput() throws {
        let parsed = MetricsParser.parse(linuxOutput)
        XCTAssertTrue(parsed.complete)

        XCTAssertEqual(parsed.cpuTotal, 10000)
        XCTAssertEqual(parsed.cpuBusy, 1500) // total - idle - iowait

        let load = try XCTUnwrap(parsed.load)
        XCTAssertEqual(load.0, 0.52, accuracy: 0.001)
        XCTAssertEqual(load.2, 0.20, accuracy: 0.001)

        XCTAssertEqual(parsed.memTotal, 2_048_000 * 1024)
        XCTAssertEqual(parsed.memUsed, (2_048_000 - 548_000) * 1024)
        XCTAssertEqual(parsed.swapTotal, 1_000_000 * 1024)
        XCTAssertEqual(parsed.swapUsed, 250_000 * 1024)
        XCTAssertEqual(try XCTUnwrap(parsed.uptime), 93784.55, accuracy: 0.001)

        // lo / veth / docker0 are excluded.
        XCTAssertEqual(parsed.netRx, 1_000_000)
        XCTAssertEqual(parsed.netTx, 5_000_000)

        // Duplicate device and loop devices dropped; mount with a space kept.
        XCTAssertEqual(parsed.disks.map(\.mount), ["/", "/mnt/data disk"])
        XCTAssertEqual(parsed.disks[1].percent, 95, accuracy: 0.01)

        let docker = try XCTUnwrap(parsed.docker)
        XCTAssertEqual(docker.availability, .available)
        XCTAssertEqual(docker.containers.map(\.name), ["web", "cache"])
        XCTAssertEqual(docker.containers.map(\.isRunning), [true, false])

        let failed = try XCTUnwrap(parsed.failedUnits)
        XCTAssertEqual(failed.map(\.name), ["nginx.service", "backup.service"])
        XCTAssertEqual(failed[0].description, "A high performance web server")
    }

    func testTruncatedOutputIsNotComplete() {
        XCTAssertFalse(MetricsParser.parse("@@STAT\ncpu  1 2 3 4\n@@LOADAVG\n0.1").complete)
    }

    func testBasicOutputSkipsExtendedSections() {
        let parsed = MetricsParser.parse("@@STAT\ncpu  1 0 1 8 0 0 0 0\n@@END")
        XCTAssertNil(parsed.docker)
        XCTAssertNil(parsed.failedUnits)
    }

    func testDockerMissingAndBroken() throws {
        let none = MetricsParser.parse("@@DOCKER\nNONE\n@@FAILED\nNONE\n@@END")
        XCTAssertEqual(try XCTUnwrap(none.docker).availability, .notInstalled)
        XCTAssertEqual(none.failedUnits, [])

        let broken = MetricsParser.parse("@@DOCKER\nERROR: permission denied while trying to connect\n@@END")
        XCTAssertEqual(
            try XCTUnwrap(broken.docker).availability,
            .unavailable("permission denied while trying to connect")
        )

        let empty = MetricsParser.parse("@@DOCKER\n@@FAILED\n@@END")
        XCTAssertEqual(try XCTUnwrap(empty.docker).availability, .available)
        XCTAssertEqual(try XCTUnwrap(empty.docker).containers.count, 0)
        XCTAssertEqual(empty.failedUnits, [])
    }

    func testDeltasBetweenTicks() throws {
        var first = MetricsParser.Parsed()
        first.cpuTotal = 1000; first.cpuBusy = 200; first.netRx = 1_000; first.netTx = 2_000
        let t0 = Date(timeIntervalSince1970: 1000)
        let a = MetricsParser.makeSample(from: first, previous: nil, now: t0)
        XCTAssertNil(a.sample.cpuPercent)
        XCTAssertNil(a.sample.netRxRate)

        var second = first
        second.cpuTotal = 1200; second.cpuBusy = 250 // 50 of 200 busy
        second.netRx = 11_000; second.netTx = 2_000
        let b = MetricsParser.makeSample(from: second, previous: a.counters, now: t0.addingTimeInterval(10))
        XCTAssertEqual(try XCTUnwrap(b.sample.cpuPercent), 25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(b.sample.netRxRate), 1000, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(b.sample.netTxRate), 0, accuracy: 0.001)

        // Counters went backwards (reboot): no negative rates.
        var third = second
        third.cpuTotal = 100; third.cpuBusy = 10; third.netRx = 5; third.netTx = 5
        let c = MetricsParser.makeSample(from: third, previous: b.counters, now: t0.addingTimeInterval(20))
        XCTAssertNil(c.sample.cpuPercent)
        XCTAssertEqual(try XCTUnwrap(c.sample.netRxRate), 0)
    }

    func testReachabilityProbe() async throws {
        let closed = await ReachabilityProbe.isReachable(host: "127.0.0.1", port: 1, timeout: 3)
        XCTAssertFalse(closed)
    }
}

@MainActor
final class MonitoringServiceTests: XCTestCase {
    nonisolated(unsafe) private var sshd: LocalSSHD!
    private let user = NSUserName()

    override func setUpWithError() throws {
        sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
    }

    override func tearDown() async throws {
        sshd?.stop()
    }

    private func config(port: Int, interval: Int = 1) throws -> ServerConfig {
        ServerConfig(
            id: UUID(), name: "Local", host: "127.0.0.1", port: port, username: user,
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: true, monitoringInterval: interval
        )
    }

    private func wait(timeout: TimeInterval = 20, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return condition()
    }

    func testCollectsMetricsFromRealSSH() async throws {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let service = MonitoringService(pool: pool)
        let server = try config(port: sshd.port)
        var ticks = 0
        service.onTick = { _, _ in ticks += 1 }

        service.sync(with: [server])
        let ok = await wait { service.state(for: server.id).history.count >= 2 }
        XCTAssertTrue(ok, "expected two samples, got \(service.state(for: server.id))")

        let state = service.state(for: server.id)
        XCTAssertEqual(state.status, .online)
        XCTAssertNotNil(state.latest)
        XCTAssertNotEqual(state.dockerAvailability, .unknown, "first tick is extended")
        XCTAssertNotNil(state.failedUnits)
        XCTAssertFalse(state.latest?.disks.isEmpty ?? true, "df works on this host")
        XCTAssertGreaterThanOrEqual(ticks, 2)

        // Disabling monitoring stops the loop.
        let disabled = ServerConfig(
            id: server.id, name: server.name, host: server.host, port: server.port, username: server.username,
            keyID: server.keyID, hostKey: server.hostKey, monitoringEnabled: false, monitoringInterval: 1
        )
        service.sync(with: [disabled])
        XCTAssertFalse(service.isMonitoring(server.id))
        XCTAssertEqual(service.state(for: server.id).status, .unknown)

        // Removing the server forgets its state.
        service.sync(with: [])
        XCTAssertNil(service.states[server.id])
        await pool.disconnectAll()
    }

    func testMarksServerOfflineAndBacksOff() async throws {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let service = MonitoringService(pool: pool, probe: { _, _ in false })
        let server = try config(port: 1)

        service.sync(with: [server])
        let ok = await wait { service.state(for: server.id).status.isOffline }
        XCTAssertTrue(ok)

        let state = service.state(for: server.id)
        if case .offline(let reason, let reachable) = state.status {
            XCTAssertFalse(reason.isEmpty)
            XCTAssertFalse(reachable)
        }
        XCTAssertNotNil(state.offlineSince)
        XCTAssertGreaterThanOrEqual(state.consecutiveFailures, 1)
        service.stopAll()
        await pool.disconnectAll()
    }

    func testWakeRefreshesStaleStateWithoutASecondPollerOrMarkingDown() async throws {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let service = MonitoringService(pool: pool)
        let server = try config(port: sshd.port, interval: 30)

        service.sync(with: [server])
        let online = await wait { service.states[server.id]?.status == .online }
        XCTAssertTrue(online)
        XCTAssertTrue(service.isMonitoring(server.id))

        let later = Date().addingTimeInterval(120)
        service.refreshAfterWake(now: later)
        XCTAssertEqual(service.state(for: server.id, now: later).status, .unknown)
        XCTAssertFalse(service.state(for: server.id, now: later).status.isOffline)
        XCTAssertTrue(service.isMonitoring(server.id))

        // Same identity must keep a single loop after the wake refresh.
        service.sync(with: [server])
        XCTAssertTrue(service.isMonitoring(server.id))

        service.sync(with: [])
        XCTAssertFalse(service.isMonitoring(server.id))
        XCTAssertNil(service.states[server.id])
        await pool.disconnectAll()
    }

    func testStaleOnlineSampleIsUnknownForDisplay() {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let service = MonitoringService(pool: pool, demo: true)
        let id = UUID()
        var state = ServerMonitorState()
        state.status = .online
        state.lastSuccess = Date(timeIntervalSince1970: 1_000)
        service.injectDemoState(state, for: id)

        let shown = service.state(for: id, now: Date(timeIntervalSince1970: 1_120))
        XCTAssertEqual(shown.status, .unknown)
        XCTAssertFalse(shown.status.isOffline)
    }
}

final class ServiceCommandsTests: XCTestCase {
    func testRejectsShellInjectionInNames() {
        XCTAssertThrowsError(try ServiceCommands.dockerAction(.stop, container: "web; rm -rf /"))
        XCTAssertThrowsError(try ServiceCommands.dockerLogs(container: "$(id)"))
        XCTAssertThrowsError(try ServiceCommands.unitAction(.restart, unit: "a b.service"))
        XCTAssertThrowsError(try ServiceCommands.unitLogs(unit: "x`id`"))
        XCTAssertThrowsError(try ServiceCommands.dockerAction(.start, container: ""))
    }

    func testBuildsExpectedCommands() throws {
        XCTAssertEqual(try ServiceCommands.dockerAction(.restart, container: "abc123"), "docker restart 'abc123' 2>&1")
        XCTAssertTrue(try ServiceCommands.dockerLogs(container: "web-1", tail: 50).contains("--tail 50"))
        let unit = try ServiceCommands.unitAction(.restart, unit: "nginx.service")
        XCTAssertTrue(unit.contains("sudo -n systemctl restart 'nginx.service'"))
        XCTAssertTrue(unit.contains("id -u"))
        XCTAssertTrue(try ServiceCommands.unitLogs(unit: "ssh@host.service").contains("journalctl -u 'ssh@host.service'"))
    }
}

@MainActor
final class ServiceControlTests: XCTestCase {
    func testRunsStubDockerAndReportsFailure() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = dir.appendingPathComponent("docker")
        try "#!/bin/sh\necho \"stub: $@\"\n[ \"$1\" = \"stop\" ] && { echo 'boom' >&2; exit 3; }\nexit 0\n"
            .write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let control = ServiceControl(pool: pool)
        let server = ServerConfig(
            id: UUID(), name: "Local", host: "127.0.0.1", port: sshd.port, username: NSUserName(),
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10
        )

        let logs = try await control.perform(
            ServiceCommands.dockerLogs(container: "abc", tail: 5, docker: shellQuote(stub.path)), on: server
        )
        XCTAssertTrue(logs.contains("stub: logs --tail 5 --timestamps abc"), logs)

        do {
            _ = try await control.perform(
                ServiceCommands.dockerAction(.stop, container: "abc", docker: shellQuote(stub.path)), on: server
            )
            XCTFail("expected failure")
        } catch let error as ServiceControlError {
            guard case .failed(let message) = error else { return XCTFail("wrong error \(error)") }
            XCTAssertTrue(message.contains("boom"), message)
        }
        await pool.disconnectAll()
    }
}

final class FormatTests: XCTestCase {
    func testZeroRateAndBytesAreNotLabelledZero() {
        XCTAssertEqual(Format.rate(0), "0 Б/с")
        XCTAssertEqual(Format.rate(0.4), "0 Б/с")
        XCTAssertEqual(Format.bytes(0), "0 Б")
        XCTAssertFalse(Format.rate(0).contains("Zero"))
        XCTAssertTrue(Format.rate(2048).hasSuffix("/с"))
    }
}
