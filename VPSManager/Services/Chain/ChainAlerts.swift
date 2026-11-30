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
    private var tunnelUp: Bool?
    private var linkAlive: [String: Bool] = [:]
    private var egressMember: String?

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

    mutating func link(name: String, alive: Bool) -> ChainAlert? {
        let previous = linkAlive[name]
        linkAlive[name] = alive
        guard let previous, previous != alive else { return nil }
        return alive ? .linkRestored(name: name) : .linkDown(name: name)
    }

    /// `primary` is the first egress in the fallback group; anything else that carries traffic is a fallback.
    mutating func egress(member: String?, primary: String?) -> ChainAlert? {
        guard let member else { return nil }
        let previous = egressMember
        egressMember = member
        guard let previous, previous != member else { return nil }
        return member == primary ? .fallbackRestored(member: member) : .fallbackActive(member: member)
    }
}
