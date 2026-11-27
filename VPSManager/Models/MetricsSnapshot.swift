import Foundation

struct DiskUsage: Identifiable, Hashable, Sendable {
    var id: String { mount }
    let filesystem: String
    let mount: String
    let total: UInt64
    let used: UInt64

    var percent: Double { total == 0 ? 0 : Double(used) / Double(total) * 100 }
}

struct DockerContainer: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let image: String
    /// `running`, `exited`, `paused`, `restarting`, `created`, `dead`.
    let state: String
    let status: String

    var isRunning: Bool { state == "running" }
}

struct FailedUnit: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let description: String
}

/// One monitoring data point for a server.
struct MetricsSample: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    /// `nil` on the first tick (CPU needs two readings to compute a delta).
    var cpuPercent: Double?
    var load1: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var memTotal: UInt64 = 0
    var memUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var swapUsed: UInt64 = 0
    var uptime: TimeInterval = 0
    /// Bytes per second; `nil` on the first tick.
    var netRxRate: Double?
    var netTxRate: Double?
    var disks: [DiskUsage] = []

    var memPercent: Double { memTotal == 0 ? 0 : Double(memUsed) / Double(memTotal) * 100 }
    var maxDiskPercent: Double { disks.map(\.percent).max() ?? 0 }
}

/// Cumulative kernel counters from a single tick, used to compute deltas between ticks.
struct RawCounters: Sendable, Equatable {
    var date: Date
    var cpuTotal: UInt64
    var cpuBusy: UInt64
    var netRx: UInt64
    var netTx: UInt64
}

enum ServerStatus: Equatable, Sendable {
    case unknown
    case online
    /// SSH tick failed. `hostReachable` is `true` if the TCP port still answers.
    case offline(reason: String, hostReachable: Bool)

    var isOnline: Bool { self == .online }
    var isOffline: Bool {
        if case .offline = self { return true }
        return false
    }
}
