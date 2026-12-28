import AppKit
import SwiftData
import SwiftUI
import UserNotifications

struct AlertsView: View {
    @Environment(AppServices.self) private var services
    @Query(sort: \AlertRule.kindRaw) private var rules: [AlertRule]

    @AppStorage(AlertSettings.enabledKey) private var enabled = true
    @AppStorage(AlertSettings.cooldownKey) private var cooldownMinutes = 30
    @AppStorage(AlertSettings.recoveryKey) private var notifyOnRecovery = true

    var body: some View {
        let alerts = services.alerts
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SectionCard(title: "Уведомления macOS") {
                    Toggle("Присылать оповещения", isOn: $enabled)
                    Toggle("Сообщать, когда всё восстановилось", isOn: $notifyOnRecovery)
                    Picker("Не повторять то же оповещение чаще, чем раз в", selection: $cooldownMinutes) {
                        ForEach([5, 15, 30, 60, 180, 720], id: \.self) { Text(label(minutes: $0)).tag($0) }
                    }
                    .frame(maxWidth: 420)
                    HStack {
                        permissionLabel(alerts.authorization)
                        Spacer()
                        if alerts.authorization == .denied {
                            // macOS asks only once; after a refusal the switch is in System Settings.
                            Button("Открыть Системные настройки") { openNotificationSettings() }
                        } else if alerts.authorization == .notDetermined {
                            Button("Разрешить уведомления") { Task { await alerts.requestAuthorization() } }
                        }
                        Button("Тестовое уведомление") { alerts.sendTest() }
                    }
                }

                SectionCard(title: "Правила") {
                    ForEach(rules) { rule in
                        RuleRow(rule: rule)
                        if rule.id != rules.last?.id { Divider() }
                    }
                    Text("Оповещения работают, пока приложение запущено и мониторинг сервера включён.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                SectionCard(title: "Последние события") {
                    if alerts.recent.isEmpty {
                        Text("Пока ничего не происходило").foregroundStyle(.secondary)
                    } else {
                        ForEach(alerts.recent) { event in
                            HStack(alignment: .top) {
                                Image(systemName: event.phase == .triggered ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                    .foregroundStyle(event.phase == .triggered ? .orange : .green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(event.title).font(.callout.weight(.medium))
                                    Text(event.message).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(event.date.formatted(date: .abbreviated, time: .standard))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        Button("Очистить") { alerts.clearRecent() }
                    }
                }
            }
            .padding(16)
        }
        .navigationTitle("Оповещения")
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await alerts.refreshAuthorization() } // back from System Settings
        }
        .task {
            alerts.seedRules()
            await alerts.refreshAuthorization()
        }
    }

    private func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    @ViewBuilder
    private func permissionLabel(_ status: UNAuthorizationStatus) -> some View {
        switch status {
        case .authorized, .provisional, .ephemeral:
            Label("Уведомления разрешены", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .denied:
            Label("Запрещены в Системных настройках → Уведомления", systemImage: "xmark.circle").foregroundStyle(.red)
        default:
            Label("Разрешение ещё не выдано", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        }
    }

    private func label(minutes: Int) -> String {
        minutes < 60 ? "\(minutes) мин" : "\(minutes / 60) ч"
    }
}

private struct RuleRow: View {
    @Bindable var rule: AlertRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(rule.kind.title, isOn: $rule.enabled).font(.callout.weight(.medium))
            if rule.enabled {
                HStack(spacing: 18) {
                    if rule.kind.hasThreshold {
                        Stepper(value: $rule.threshold, in: 10...100, step: 5) {
                            Text("Порог: \(Int(rule.threshold))%").monospacedDigit()
                        }
                        .frame(maxWidth: 200)
                    }
                    if rule.kind.hasDuration {
                        Picker("Дольше", selection: $rule.durationSeconds) {
                            ForEach(durations, id: \.self) { Text(label(seconds: $0)).tag($0) }
                        }
                        .frame(maxWidth: 220)
                    }
                }
                .padding(.leading, 20)
            }
        }
    }

    private var durations: [Int] {
        var base = [0, 30, 60, 120, 300, 600, 900, 1800]
        if !base.contains(rule.durationSeconds) { base.append(rule.durationSeconds); base.sort() }
        return base
    }

    private func label(seconds: Int) -> String {
        switch seconds {
        case 0: "сразу"
        case ..<60: "\(seconds) с"
        default: "\(seconds / 60) мин"
        }
    }
}
