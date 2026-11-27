import Foundation
import SwiftData

enum AlertKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case cpuHigh
    case memoryHigh
    case diskHigh
    case serverOffline
    case containerDown
    case failedUnit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpuHigh: "Высокая загрузка CPU"
        case .memoryHigh: "Высокое использование RAM"
        case .diskHigh: "Диск заполнен"
        case .serverOffline: "Сервер недоступен"
        case .containerDown: "Контейнер остановился"
        case .failedUnit: "Упал systemd-сервис"
        }
    }

    /// Whether the rule has a numeric threshold (percent).
    var hasThreshold: Bool {
        switch self {
        case .cpuHigh, .memoryHigh, .diskHigh: true
        default: false
        }
    }

    /// Whether the rule has a "condition must hold for N seconds" setting.
    var hasDuration: Bool {
        switch self {
        case .cpuHigh, .memoryHigh, .serverOffline: true
        default: false
        }
    }

    var defaultThreshold: Double {
        switch self {
        case .cpuHigh: 90
        case .memoryHigh: 90
        case .diskHigh: 90
        default: 0
        }
    }

    var defaultDuration: Int {
        switch self {
        case .cpuHigh: 300
        case .memoryHigh: 300
        case .serverOffline: 60
        default: 0
        }
    }
}

@Model
final class AlertRule {
    @Attribute(.unique) var kindRaw: String
    var enabled: Bool
    /// Percent threshold (ignored for rules without one).
    var threshold: Double
    /// Seconds the condition must hold before alerting (ignored for rules without one).
    var durationSeconds: Int

    init(kind: AlertKind, enabled: Bool = true, threshold: Double? = nil, durationSeconds: Int? = nil) {
        self.kindRaw = kind.rawValue
        self.enabled = enabled
        self.threshold = threshold ?? kind.defaultThreshold
        self.durationSeconds = durationSeconds ?? kind.defaultDuration
    }

    var kind: AlertKind { AlertKind(rawValue: kindRaw) ?? .cpuHigh }

    var spec: AlertRuleSpec {
        AlertRuleSpec(kind: kind, enabled: enabled, threshold: threshold, durationSeconds: durationSeconds)
    }
}

/// `Sendable` value form of `AlertRule`.
struct AlertRuleSpec: Hashable, Sendable {
    let kind: AlertKind
    let enabled: Bool
    let threshold: Double
    let durationSeconds: Int

    static var defaults: [AlertRuleSpec] {
        AlertKind.allCases.map {
            AlertRuleSpec(kind: $0, enabled: true, threshold: $0.defaultThreshold, durationSeconds: $0.defaultDuration)
        }
    }
}
