import Foundation
import Observation
import SwiftData
import UserNotifications

protocol AlertNotifier: Sendable {
    func send(title: String, body: String) async
}

/// macOS notifications through `UNUserNotificationCenter`.
///
/// `@unchecked Sendable`: the class has no mutable state; `UNUserNotificationCenter` is safe to use from any thread
/// and is only needed because `NSObject` subclasses cannot get an automatic `Sendable` conformance.
final class SystemNotifier: NSObject, AlertNotifier, UNUserNotificationCenterDelegate, @unchecked Sendable {
    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func send(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    // Show banners even while the app is frontmost.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

/// User-tunable global alert settings (backed by `UserDefaults`, also bound with `@AppStorage` in the UI).
enum AlertSettings {
    static let enabledKey = "alerts.enabled"
    static let cooldownKey = "alerts.cooldownMinutes"
    static let recoveryKey = "alerts.notifyOnRecovery"

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var cooldownMinutes: Int { UserDefaults.standard.object(forKey: cooldownKey) as? Int ?? 30 }
    static var notifyOnRecovery: Bool { UserDefaults.standard.object(forKey: recoveryKey) as? Bool ?? true }
}

/// Connects monitoring ticks to the evaluator, stores the rules in SwiftData and delivers notifications.
@MainActor
@Observable
final class AlertCenter {
    static let maxRecent = 100

    private(set) var recent: [AlertEvent] = []
    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let notifier: AlertNotifier
    @ObservationIgnored private let systemNotifier: SystemNotifier?
    @ObservationIgnored private var evaluator = AlertEvaluator()
    @ObservationIgnored private var knownServerIDs: Set<UUID> = []

    init(context: ModelContext, notifier: AlertNotifier, systemNotifier: SystemNotifier? = nil) {
        self.context = context
        self.notifier = notifier
        self.systemNotifier = systemNotifier
        seedRules()
    }

    /// Makes sure every alert kind has a rule row (also picks up kinds added in future versions).
    func seedRules() {
        let existing = Set((try? context.fetch(FetchDescriptor<AlertRule>()))?.map(\.kindRaw) ?? [])
        for kind in AlertKind.allCases where !existing.contains(kind.rawValue) {
            context.insert(AlertRule(kind: kind))
        }
        try? context.save()
    }

    func currentRules() -> [AlertRuleSpec] {
        let rules = (try? context.fetch(FetchDescriptor<AlertRule>())) ?? []
        return rules.isEmpty ? AlertRuleSpec.defaults : rules.map(\.spec)
    }

    // MARK: Monitoring hooks

    func handle(config: ServerConfig, state: ServerMonitorState) {
        guard AlertSettings.enabled else {
            evaluator.reset(serverID: config.id)
            return
        }
        let events = evaluator.evaluate(
            server: config,
            state: state,
            rules: currentRules(),
            cooldown: TimeInterval(AlertSettings.cooldownMinutes * 60)
        )
        for event in events { deliver(event) }
    }

    /// Forget alert state of servers whose monitoring was turned off or that were deleted.
    func sync(with servers: [ServerConfig]) {
        let all = Set(servers.map(\.id))
        let active = Set(servers.filter(\.monitoringEnabled).map(\.id))
        for id in knownServerIDs.union(all) where !active.contains(id) {
            evaluator.reset(serverID: id)
        }
        knownServerIDs = all
    }

    func acknowledgeContainerStop(serverID: UUID, name: String) {
        evaluator.acknowledgeContainer(serverID: serverID, name: name)
    }

    // MARK: Delivery

    private func deliver(_ event: AlertEvent) {
        recent.insert(event, at: 0)
        if recent.count > Self.maxRecent { recent.removeLast(recent.count - Self.maxRecent) }

        if event.phase == .recovered, !AlertSettings.notifyOnRecovery { return }
        let notifier = notifier
        let title = event.title
        let body = event.message
        Task { await notifier.send(title: title, body: body) }
    }

    func clearRecent() { recent.removeAll() }

    // MARK: Permission

    func refreshAuthorization() async {
        guard let systemNotifier else { return }
        authorization = await systemNotifier.authorizationStatus()
    }

    func requestAuthorization() async {
        guard let systemNotifier else { return }
        await systemNotifier.requestAuthorization()
        authorization = await systemNotifier.authorizationStatus()
    }

    func sendTest() {
        let notifier = notifier
        Task { await notifier.send(title: "VPS Manager", body: "Тестовое уведомление: оповещения работают") }
    }
}
