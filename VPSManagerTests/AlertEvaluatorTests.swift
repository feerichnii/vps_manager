import XCTest
@testable import VPSManager

final class AlertEvaluatorTests: XCTestCase {
    private let server = ServerConfig(
        id: UUID(), name: "web1", host: "h", port: 22, username: "root",
        keyID: UUID(), hostKey: nil, monitoringEnabled: true, monitoringInterval: 10
    )
    private let t0 = Date(timeIntervalSince1970: 10_000)
    private let cooldown: TimeInterval = 600

    private func rules(
        cpu: Double = 90, cpuDuration: Int = 60, offlineDuration: Int = 60, disabled: Set<AlertKind> = []
    ) -> [AlertRuleSpec] {
        AlertKind.allCases.map {
            let duration = $0 == .cpuHigh ? cpuDuration : ($0 == .serverOffline ? offlineDuration : $0.defaultDuration)
            return AlertRuleSpec(
                kind: $0, enabled: !disabled.contains($0),
                threshold: $0 == .cpuHigh ? cpu : $0.defaultThreshold, durationSeconds: duration
            )
        }
    }

    private func online(
        cpu: Double? = 10, mem: Double = 10, disks: [DiskUsage] = [],
        containers: [DockerContainer]? = nil, failed: [FailedUnit]? = nil
    ) -> ServerMonitorState {
        var sample = MetricsSample(date: t0)
        sample.cpuPercent = cpu
        sample.memTotal = 1000
        sample.memUsed = UInt64(mem * 10)
        sample.disks = disks
        var state = ServerMonitorState()
        state.status = .online
        state.latest = sample
        if let containers {
            state.dockerAvailability = .available
            state.containers = containers
        }
        state.failedUnits = failed
        return state
    }

    private func container(_ name: String, running: Bool) -> DockerContainer {
        DockerContainer(id: name + "id", name: name, image: "img", state: running ? "running" : "exited",
                        status: running ? "Up" : "Exited (1)")
    }

    func testCPUNeedsToHoldForDurationThenFiresOnceAndRecovers() {
        var evaluator = AlertEvaluator()
        let high = online(cpu: 95)

        XCTAssertTrue(evaluator.evaluate(server: server, state: high, rules: rules(), cooldown: cooldown, now: t0).isEmpty)
        XCTAssertTrue(evaluator.evaluate(server: server, state: high, rules: rules(), cooldown: cooldown, now: t0 + 30).isEmpty)

        let fired = evaluator.evaluate(server: server, state: high, rules: rules(), cooldown: cooldown, now: t0 + 61)
        XCTAssertEqual(fired.map(\.kind), [.cpuHigh])
        XCTAssertEqual(fired.first?.phase, .triggered)

        // Still high: no repeat.
        XCTAssertTrue(evaluator.evaluate(server: server, state: high, rules: rules(), cooldown: cooldown, now: t0 + 120).isEmpty)

        let recovered = evaluator.evaluate(server: server, state: online(cpu: 20), rules: rules(), cooldown: cooldown, now: t0 + 130)
        XCTAssertEqual(recovered.map(\.phase), [.recovered])
    }

    func testUnknownStateDoesNotFireOrRecover() {
        var evaluator = AlertEvaluator()
        let high = online(cpu: 95)
        _ = evaluator.evaluate(server: server, state: high, rules: rules(cpuDuration: 0), cooldown: cooldown, now: t0)
        var stale = high
        stale.status = .unknown
        XCTAssertTrue(evaluator.evaluate(server: server, state: stale, rules: rules(cpuDuration: 0), cooldown: cooldown, now: t0 + 10).isEmpty)
        // Fresh data still high: the earlier firing stays quiet, stale was not treated as recovery.
        XCTAssertTrue(evaluator.evaluate(server: server, state: high, rules: rules(cpuDuration: 0), cooldown: cooldown, now: t0 + 20).isEmpty)
    }

    func testStaleSampleIsUnknownNotDown() {
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(MonitorFreshness.isStale(lastSuccess: now.addingTimeInterval(-61), interval: 10, now: now))
        XCTAssertFalse(MonitorFreshness.isStale(lastSuccess: now.addingTimeInterval(-15), interval: 10, now: now))
        XCTAssertTrue(MonitorFreshness.isStale(lastSuccess: nil, interval: 10, now: now))
    }

    func testShortSpikeDoesNotFire() {
        var evaluator = AlertEvaluator()
        _ = evaluator.evaluate(server: server, state: online(cpu: 99), rules: rules(), cooldown: cooldown, now: t0)
        _ = evaluator.evaluate(server: server, state: online(cpu: 5), rules: rules(), cooldown: cooldown, now: t0 + 20)
        // Spike restarts the clock.
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(cpu: 99), rules: rules(), cooldown: cooldown, now: t0 + 70).isEmpty)
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(cpu: 99), rules: rules(), cooldown: cooldown, now: t0 + 100).isEmpty)
    }

    func testCooldownSuppressesFlapping() {
        var evaluator = AlertEvaluator()
        let r = rules(cpuDuration: 0)
        XCTAssertEqual(evaluator.evaluate(server: server, state: online(cpu: 99), rules: r, cooldown: cooldown, now: t0).count, 1)
        XCTAssertEqual(evaluator.evaluate(server: server, state: online(cpu: 1), rules: r, cooldown: cooldown, now: t0 + 10).map(\.phase), [.recovered])
        // Breaches again inside the cooldown → silent.
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(cpu: 99), rules: r, cooldown: cooldown, now: t0 + 20).isEmpty)
        // Still breached after the cooldown → fires.
        XCTAssertEqual(evaluator.evaluate(server: server, state: online(cpu: 99), rules: r, cooldown: cooldown, now: t0 + 700).map(\.phase), [.triggered])
    }

    func testOfflineUsesOfflineSinceAndRecoversWhenOnlineAgain() {
        var evaluator = AlertEvaluator()
        var offline = ServerMonitorState()
        offline.status = .offline(reason: "timeout", hostReachable: false)
        offline.offlineSince = t0

        XCTAssertTrue(evaluator.evaluate(server: server, state: offline, rules: rules(), cooldown: cooldown, now: t0 + 30).isEmpty)
        let fired = evaluator.evaluate(server: server, state: offline, rules: rules(), cooldown: cooldown, now: t0 + 70)
        XCTAssertEqual(fired.map(\.kind), [.serverOffline])
        XCTAssertTrue(fired[0].message.contains("timeout"))

        let back = evaluator.evaluate(server: server, state: online(), rules: rules(), cooldown: cooldown, now: t0 + 100)
        XCTAssertEqual(back.map(\.phase), [.recovered])
    }

    func testOfflineFreezesOtherConditions() {
        var evaluator = AlertEvaluator()
        let r = rules(cpuDuration: 0)
        XCTAssertEqual(evaluator.evaluate(server: server, state: online(cpu: 99), rules: r, cooldown: cooldown, now: t0).count, 1)

        var offline = ServerMonitorState()
        offline.status = .offline(reason: "x", hostReachable: true)
        offline.offlineSince = t0 + 5
        _ = evaluator.evaluate(server: server, state: offline, rules: r, cooldown: cooldown, now: t0 + 10)

        // After reconnect with normal CPU the CPU recovery is reported (state was kept, not silently dropped).
        let events = evaluator.evaluate(server: server, state: online(cpu: 1), rules: r, cooldown: cooldown, now: t0 + 20)
        XCTAssertTrue(events.contains { $0.kind == .cpuHigh && $0.phase == .recovered })
    }

    func testDiskPerMountAndDisabledRule() {
        var evaluator = AlertEvaluator()
        let disks = [
            DiskUsage(filesystem: "/dev/a", mount: "/", total: 100, used: 50),
            DiskUsage(filesystem: "/dev/b", mount: "/data", total: 100, used: 95),
        ]
        let events = evaluator.evaluate(server: server, state: online(disks: disks), rules: rules(), cooldown: cooldown, now: t0)
        XCTAssertEqual(events.map(\.subject), ["/data"])

        var other = AlertEvaluator()
        XCTAssertTrue(other.evaluate(server: server, state: online(disks: disks), rules: rules(disabled: [.diskHigh]), cooldown: cooldown, now: t0).isEmpty)
    }

    func testContainerOnlyAlertsAfterBeingSeenRunning() {
        var evaluator = AlertEvaluator()
        // Stopped from the start: no alert.
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(containers: [container("db", running: false)]),
                                         rules: rules(), cooldown: cooldown, now: t0).isEmpty)
        // Seen running, then goes down: alert.
        _ = evaluator.evaluate(server: server, state: online(containers: [container("web", running: true)]),
                               rules: rules(), cooldown: cooldown, now: t0 + 10)
        let down = evaluator.evaluate(server: server, state: online(containers: [container("web", running: false)]),
                                      rules: rules(), cooldown: cooldown, now: t0 + 20)
        XCTAssertEqual(down.map(\.kind), [.containerDown])
        XCTAssertEqual(down.first?.subject, "web")
        // Back up: recovery.
        let up = evaluator.evaluate(server: server, state: online(containers: [container("web", running: true)]),
                                    rules: rules(), cooldown: cooldown, now: t0 + 30)
        XCTAssertEqual(up.map(\.phase), [.recovered])
    }

    func testAcknowledgedContainerStopIsSilent() {
        var evaluator = AlertEvaluator()
        _ = evaluator.evaluate(server: server, state: online(containers: [container("web", running: true)]),
                               rules: rules(), cooldown: cooldown, now: t0)
        evaluator.acknowledgeContainer(serverID: server.id, name: "web")
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(containers: [container("web", running: false)]),
                                         rules: rules(), cooldown: cooldown, now: t0 + 10).isEmpty)
    }

    func testFailedUnitFiresAndRecoversWhenGone() {
        var evaluator = AlertEvaluator()
        let unit = FailedUnit(name: "nginx.service", description: "web")
        XCTAssertEqual(evaluator.evaluate(server: server, state: online(failed: [unit]), rules: rules(), cooldown: cooldown, now: t0).map(\.kind), [.failedUnit])
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(failed: [unit]), rules: rules(), cooldown: cooldown, now: t0 + 10).isEmpty)
        let gone = evaluator.evaluate(server: server, state: online(failed: []), rules: rules(), cooldown: cooldown, now: t0 + 20)
        XCTAssertEqual(gone.map(\.phase), [.recovered])
    }

    func testResetClearsState() {
        var evaluator = AlertEvaluator()
        let r = rules(cpuDuration: 0)
        _ = evaluator.evaluate(server: server, state: online(cpu: 99), rules: r, cooldown: 0, now: t0)
        evaluator.reset(serverID: server.id)
        // After reset no recovery is emitted for the old condition.
        XCTAssertTrue(evaluator.evaluate(server: server, state: online(cpu: 1), rules: r, cooldown: 0, now: t0 + 10).isEmpty)
    }
}
