import Foundation

struct AlertEvent: Identifiable, Sendable {
    enum Phase: Sendable { case triggered, recovered }

    let id = UUID()
    let date: Date
    let serverID: UUID
    let serverName: String
    let kind: AlertKind
    let subject: String
    let phase: Phase
    let message: String

    var title: String {
        switch phase {
        case .triggered: "\(serverName): \(kind.title)"
        case .recovered: "\(serverName): в норме"
        }
    }
}

/// Pure alert state machine. Feed it every monitoring tick; it returns the events that should be shown.
///
/// - A condition must hold for the rule's duration before it fires.
/// - Once fired it stays quiet while the condition persists; when it clears a "recovered" event is emitted.
/// - `cooldown` is the minimum gap between two firings of the same condition (suppresses flapping).
/// - While a server is offline, conditions that need fresh data are frozen rather than cleared.
struct AlertEvaluator {
    private struct Key: Hashable {
        let serverID: UUID
        let kind: AlertKind
        let subject: String
    }

    private struct Condition {
        let kind: AlertKind
        let subject: String
        let breached: Bool
        /// When the condition is known to have started (e.g. offline since); otherwise "first seen".
        var since: Date?
        let message: String
        let recoveryMessage: String
    }

    private var breachStart: [Key: Date] = [:]
    private var fired: Set<Key> = []
    private var lastFired: [Key: Date] = [:]
    /// Container names seen running per server — only those can "go down".
    private var seenRunning: [UUID: Set<String>] = [:]

    mutating func evaluate(
        server: ServerConfig,
        state: ServerMonitorState,
        rules: [AlertRuleSpec],
        cooldown: TimeInterval,
        now: Date = Date()
    ) -> [AlertEvent] {
        let enabled = Dictionary(rules.filter(\.enabled).map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
        var conditions: [Condition] = []
        var authoritative: Set<AlertKind> = []

        switch state.status {
        case .unknown:
            return []

        case .offline(let reason, let hostReachable):
            if enabled[.serverOffline] != nil {
                authoritative.insert(.serverOffline)
                let how = hostReachable ? "порт отвечает, но SSH недоступен" : "хост не отвечает"
                conditions.append(Condition(
                    kind: .serverOffline, subject: "", breached: true, since: state.offlineSince,
                    message: "\(how.prefix(1).uppercased() + how.dropFirst()): \(reason)",
                    recoveryMessage: "Сервер снова доступен"
                ))
            }

        case .online:
            if enabled[.serverOffline] != nil {
                authoritative.insert(.serverOffline)
                conditions.append(Condition(
                    kind: .serverOffline, subject: "", breached: false, since: nil,
                    message: "", recoveryMessage: "Сервер снова доступен"
                ))
            }
            if let latest = state.latest {
                if let rule = enabled[.cpuHigh], let cpu = latest.cpuPercent {
                    authoritative.insert(.cpuHigh)
                    conditions.append(Condition(
                        kind: .cpuHigh, subject: "", breached: cpu >= rule.threshold, since: nil,
                        message: "CPU \(Format.percent(cpu)) (порог \(Format.percent(rule.threshold)))",
                        recoveryMessage: "CPU снова в норме: \(Format.percent(cpu))"
                    ))
                }
                if let rule = enabled[.memoryHigh], latest.memTotal > 0 {
                    authoritative.insert(.memoryHigh)
                    conditions.append(Condition(
                        kind: .memoryHigh, subject: "", breached: latest.memPercent >= rule.threshold, since: nil,
                        message: "RAM \(Format.percent(latest.memPercent)) (порог \(Format.percent(rule.threshold)))",
                        recoveryMessage: "RAM снова в норме: \(Format.percent(latest.memPercent))"
                    ))
                }
                if let rule = enabled[.diskHigh] {
                    authoritative.insert(.diskHigh)
                    for disk in latest.disks {
                        conditions.append(Condition(
                            kind: .diskHigh, subject: disk.mount, breached: disk.percent >= rule.threshold, since: nil,
                            message: "Диск \(disk.mount): \(Format.percent(disk.percent)) (порог \(Format.percent(rule.threshold)))",
                            recoveryMessage: "Диск \(disk.mount) снова в норме: \(Format.percent(disk.percent))"
                        ))
                    }
                }
            }

            if enabled[.containerDown] != nil, state.dockerAvailability == .available {
                authoritative.insert(.containerDown)
                let before = seenRunning[server.id] ?? []
                var after: Set<String> = []
                for container in state.containers {
                    if container.isRunning {
                        after.insert(container.name)
                        conditions.append(Condition(
                            kind: .containerDown, subject: container.name, breached: false, since: nil,
                            message: "", recoveryMessage: "Контейнер \(container.name) снова работает"
                        ))
                    } else if before.contains(container.name) {
                        after.insert(container.name)
                        conditions.append(Condition(
                            kind: .containerDown, subject: container.name, breached: true, since: nil,
                            message: "Контейнер \(container.name) (\(container.image)): \(container.status)",
                            recoveryMessage: ""
                        ))
                    }
                }
                seenRunning[server.id] = after
            }

            if enabled[.failedUnit] != nil, let failed = state.failedUnits {
                authoritative.insert(.failedUnit)
                for unit in failed {
                    conditions.append(Condition(
                        kind: .failedUnit, subject: unit.name, breached: true, since: nil,
                        message: "\(unit.name)\(unit.description.isEmpty ? "" : " — \(unit.description)")",
                        recoveryMessage: "\(unit.name) больше не в списке упавших"
                    ))
                }
            }
        }

        var events: [AlertEvent] = []
        var seen: Set<Key> = []

        func event(_ phase: AlertEvent.Phase, _ key: Key, _ message: String) -> AlertEvent {
            AlertEvent(
                date: now, serverID: server.id, serverName: server.name, kind: key.kind,
                subject: key.subject, phase: phase, message: message
            )
        }

        for condition in conditions {
            let key = Key(serverID: server.id, kind: condition.kind, subject: condition.subject)
            seen.insert(key)
            if condition.breached {
                let start = breachStart[key] ?? condition.since ?? now
                breachStart[key] = start
                let required = condition.kind.hasDuration ? TimeInterval(enabled[condition.kind]?.durationSeconds ?? 0) : 0
                let coolingDown = lastFired[key].map { now.timeIntervalSince($0) < cooldown } ?? false
                if !fired.contains(key), now.timeIntervalSince(start) >= required, !coolingDown {
                    fired.insert(key)
                    lastFired[key] = now
                    events.append(event(.triggered, key, condition.message))
                }
            } else {
                breachStart[key] = nil
                if fired.remove(key) != nil {
                    events.append(event(.recovered, key, condition.recoveryMessage))
                }
            }
        }

        // Keys that had state but produced no condition this tick.
        for key in Set(breachStart.keys).union(fired) where key.serverID == server.id && !seen.contains(key) {
            if enabled[key.kind] == nil {
                clear(key) // rule was switched off
            } else if authoritative.contains(key.kind) {
                let wasFired = fired.contains(key)
                clear(key) // the thing disappeared (container removed, disk unmounted, unit recovered)
                if wasFired {
                    events.append(event(.recovered, key, "\(key.kind.title): \(key.subject.isEmpty ? "в норме" : "\(key.subject) — в норме")"))
                }
            } // else: no fresh data this tick (offline) — keep as is
        }
        return events
    }

    /// Drops all state for a server (monitoring turned off, server deleted).
    mutating func reset(serverID: UUID) {
        for key in Set(breachStart.keys).union(fired) where key.serverID == serverID { clear(key) }
        seenRunning[serverID] = nil
    }

    /// The user stopped this container deliberately — don't alert about it.
    mutating func acknowledgeContainer(serverID: UUID, name: String) {
        seenRunning[serverID]?.remove(name)
        clear(Key(serverID: serverID, kind: .containerDown, subject: name))
    }

    private mutating func clear(_ key: Key) {
        breachStart[key] = nil
        fired.remove(key)
    }
}
