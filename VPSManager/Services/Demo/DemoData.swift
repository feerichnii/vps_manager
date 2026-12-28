import Foundation
import SwiftData

/// Fake servers and metrics for reviewing the UI (`open VPSManager.app --args --demo`).
/// Runs on an in-memory store and never polls the network.
enum DemoData {
    static var isEnabled: Bool { CommandLine.arguments.contains("--demo") }

    private static let webID = UUID(uuidString: "00000000-0000-0000-0000-00000000DE01")!
    private static let backupID = UUID(uuidString: "00000000-0000-0000-0000-00000000DE02")!
    private static let gib: UInt64 = 1024 * 1024 * 1024

    static func seed(_ context: ModelContext) {
        context.insert(Server(id: webID, name: "web-prod", host: "203.0.113.10", username: "deploy", monitoringInterval: 10))
        context.insert(Server(id: backupID, name: "backup-01", host: "198.51.100.7", port: 2222, username: "root", monitoringInterval: 30))
        try? context.save()
    }

    @MainActor
    static func populate(_ monitoring: MonitoringService) {
        let now = Date()
        monitoring.injectDemoState(webState(now: now), for: webID)
        monitoring.injectDemoState(offlineState(now: now), for: backupID)
    }

    // MARK: States

    static func webState(now: Date) -> ServerMonitorState {
        let history = makeHistory(now: now, count: 120, step: 30)
        var state = ServerMonitorState()
        state.status = .online
        state.latest = history.last
        state.history = history
        state.lastUpdate = now
        state.lastSuccess = now
        state.dockerAvailability = .available
        state.containers = [
            DockerContainer(id: "a1", name: "nginx", image: "nginx:1.27", state: "running", status: "Up 3 days"),
            DockerContainer(id: "b2", name: "api", image: "ghcr.io/acme/api:2.4.1", state: "running", status: "Up 3 hours"),
            DockerContainer(id: "c3", name: "postgres", image: "postgres:16", state: "running", status: "Up 3 days (healthy)"),
            DockerContainer(id: "d4", name: "worker", image: "ghcr.io/acme/worker:2.4.1", state: "restarting", status: "Restarting (1) 12 seconds ago"),
            DockerContainer(id: "e5", name: "redis", image: "redis:7", state: "exited", status: "Exited (0) 2 days ago"),
        ]
        state.failedUnits = [FailedUnit(name: "backup-db.service", description: "Nightly database dump")]
        return state
    }

    static func offlineState(now: Date) -> ServerMonitorState {
        var state = ServerMonitorState()
        state.status = .offline(reason: "Connection timed out", hostReachable: false)
        state.offlineSince = now.addingTimeInterval(-7 * 60)
        state.consecutiveFailures = 14
        state.lastUpdate = now.addingTimeInterval(-7 * 60)
        state.history = makeHistory(now: now.addingTimeInterval(-7 * 60), count: 60, step: 30, base: 22)
        state.latest = state.history.last
        return state
    }

    // MARK: Samples

    static func makeHistory(now: Date, count: Int, step: TimeInterval, base: Double = 38) -> [MetricsSample] {
        (0..<count).map { i in
            let x = Double(i)
            let date = now.addingTimeInterval(-Double(count - 1 - i) * step)
            var sample = MetricsSample(date: date)
            let jitter = Double((i * 37) % 11) - 5
            sample.cpuPercent = min(100, max(2, base + 22 * sin(x / 7) + jitter))
            sample.memTotal = 4 * gib
            sample.memUsed = UInt64(Double(4 * gib) * (0.58 + 0.06 * sin(x / 13)))
            sample.swapTotal = 2 * gib
            sample.swapUsed = UInt64(Double(2 * gib) * (0.12 + 0.03 * sin(x / 9)))
            sample.load1 = max(0.05, base / 40 + 0.4 * sin(x / 5) + 0.2)
            sample.load5 = max(0.05, base / 45 + 0.2 * sin(x / 11) + 0.2)
            sample.load15 = max(0.05, base / 50 + 0.1 * sin(x / 21) + 0.2)
            sample.uptime = 1_209_600 + x * step
            sample.netRxRate = 900_000 + 700_000 * abs(sin(x / 4))
            sample.netTxRate = 250_000 + 180_000 * abs(cos(x / 6))
            sample.disks = [
                DiskUsage(filesystem: "/dev/vda1", mount: "/", total: 80 * gib, used: 52 * gib),
                DiskUsage(filesystem: "/dev/vdb1", mount: "/var/lib/postgresql", total: 200 * gib, used: 171 * gib),
            ]
            return sample
        }
    }
}
