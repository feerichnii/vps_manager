import Foundation

/// What the tunnel looks like right now, reduced to what the alerts care about.
enum TunnelReading: Equatable, Sendable {
    case stopped
    case up
    case down(String)
}

/// A change in the chain worth telling the user about. Recovery alerts follow the "notify on recovery" setting.
enum ChainAlert: Equatable, Sendable {
    case tunnelDown(reason: String)
    case tunnelRestored
    case linkDown(name: String)
    case linkRestored(name: String)
    /// Traffic goes through a fallback egress because the primary one is not carrying it.
    case fallbackActive(member: String)
    case fallbackRestored(member: String)

    var isRecovery: Bool {
        switch self {
        case .tunnelRestored, .linkRestored, .fallbackRestored: true
        case .tunnelDown, .linkDown, .fallbackActive: false
        }
    }

    var title: String {
        switch self {
        case .tunnelDown: "Туннель к ingress недоступен"
        case .tunnelRestored: "Туннель восстановлен"
        case .linkDown(let name): "Связь \(name) недоступна"
        case .linkRestored(let name): "Связь \(name) восстановлена"
        case .fallbackActive(let member): "Цепочка переключилась на \(member)"
        case .fallbackRestored(let member): "Цепочка вернулась на \(member)"
        }
    }

    var detail: String? {
        switch self {
        case .tunnelDown(let reason): reason
        case .fallbackActive: "трафик идёт через резервный выход"
        default: nil
        }
    }
}

/// Turns successive readings into alerts. Only transitions produce alerts: the first reading of each kind is a
/// baseline, so starting the app while a link is already down does not notify.
struct ChainAlertTracker: Equatable {
    private static let debounceSamples = 2

    private struct PendingLink: Equatable {
        var alive: Bool
        var count: Int
    }

    private struct PendingEgress: Equatable {
        var member: String
        var count: Int
    }

    private var tunnelUp: Bool?
    private var linkAlive: [String: Bool] = [:]
    private var egressMember: String?
    private var pendingLink: [String: PendingLink] = [:]
    private var pendingEgress: PendingEgress?

    mutating func tunnel(_ reading: TunnelReading) -> [ChainAlert] {
        switch reading {
        case .stopped:
            tunnelUp = nil
            return []
        case .up:
            defer { tunnelUp = true }
            return tunnelUp == false ? [.tunnelRestored] : []
        case .down(let reason):
            defer { tunnelUp = false }
            return tunnelUp == true ? [.tunnelDown(reason: reason)] : []
        }
    }

    /// `alive == nil` — no reading this round (mihomo has not checked the link): the pending sample is dropped,
    /// so two non-consecutive readings never add up to a debounced alert.
    mutating func link(name: String, alive: Bool?) -> ChainAlert? {
        guard let alive else {
            pendingLink[name] = nil
            return nil
        }
        let previous = linkAlive[name]
        guard let previous else {
            linkAlive[name] = alive
            pendingLink[name] = nil
            return nil
        }
        guard previous != alive else {
            pendingLink[name] = nil
            return nil
        }
        if let pending = pendingLink[name], pending.alive == alive {
            let next = pending.count + 1
            if next >= Self.debounceSamples {
                linkAlive[name] = alive
                pendingLink[name] = nil
                return alive ? .linkRestored(name: name) : .linkDown(name: name)
            }
            pendingLink[name] = PendingLink(alive: alive, count: next)
            return nil
        }
        pendingLink[name] = PendingLink(alive: alive, count: 1)
        return nil
    }

    /// `primary` is the first egress in the fallback group; anything else that carries traffic is a fallback.
    mutating func egress(member: String?, primary: String?) -> ChainAlert? {
        guard let member else {
            pendingEgress = nil // no reading: consecutive means consecutive
            return nil
        }
        let previous = egressMember
        guard let previous else {
            egressMember = member
            pendingEgress = nil
            return nil
        }
        guard previous != member else {
            pendingEgress = nil
            return nil
        }
        if let pendingEgress, pendingEgress.member == member {
            let next = pendingEgress.count + 1
            if next >= Self.debounceSamples {
                self.egressMember = member
                self.pendingEgress = nil
                return member == primary ? .fallbackRestored(member: member) : .fallbackActive(member: member)
            }
            self.pendingEgress = PendingEgress(member: member, count: next)
            return nil
        }
        pendingEgress = PendingEgress(member: member, count: 1)
        return nil
    }
}
