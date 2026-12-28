import AppKit
import SwiftUI

/// App-wide settings (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            LogSettingsView()
                .tabItem { Label("Логи", systemImage: "doc.text") }
            SecuritySettingsView()
                .tabItem { Label("Безопасность", systemImage: "lock.shield") }
            AboutSettingsView()
                .tabItem { Label("О программе", systemImage: "info.circle") }
            LicensesView()
                .tabItem { Label("Лицензии", systemImage: "doc.plaintext") }
        }
        .frame(width: 560, height: 560)
    }
}

struct LogSettingsView: View {
    @AppStorage(LogSettings.Key.enabled) private var enabled = true
    @AppStorage(LogSettings.Key.retentionDays) private var retentionDays = 30
    @AppStorage(LogSettings.Key.maxMegabytes) private var maxMegabytes = 200
    @AppStorage(LogSettings.Key.maskSecrets) private var maskSecrets = true
    @AppStorage(LogSettings.Key.excludeFromBackup) private var excludeFromBackup = true
    @State private var pruneMessage: String?

    var body: some View {
        Form {
            Section {
                Toggle("Записывать логи терминала и команд", isOn: $enabled)
                Text("Логи содержат всё, что выводится в терминале, включая эхо введённых команд, и хранятся на диске в открытом виде. Доступ закрыт для других пользователей Mac (права 0700/0600), но файлы читают все программы, запущенные от вашего имени.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Хранение") {
                Picker("Удалять логи старше", selection: $retentionDays) {
                    Text("7 дней").tag(7)
                    Text("30 дней").tag(30)
                    Text("90 дней").tag(90)
                    Text("Хранить бессрочно").tag(0)
                }
                Picker("Лимит на сервер", selection: $maxMegabytes) {
                    Text("50 МБ").tag(50)
                    Text("200 МБ").tag(200)
                    Text("1 ГБ").tag(1024)
                    Text("Без лимита").tag(0)
                }
                Text("Очистка выполняется при запуске и раз в сутки. Сначала удаляются самые старые файлы; один файл перестаёт расти по достижении лимита.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Очистить сейчас") {
                        let result = LogStore.shared.prune()
                        pruneMessage = result.removedTotal == 0 ? "Нечего удалять." : "Удалено файлов: \(result.removedTotal)."
                    }
                    Button("Показать в Finder") {
                        LogStore.shared.prepareRoot()
                        NSWorkspace.shared.activateFileViewerSelecting([LogStore.shared.root])
                    }
                    if let pruneMessage { Text(pruneMessage).font(.caption).foregroundStyle(.secondary) }
                }
            }

            Section("Приватность") {
                Toggle("Скрывать секреты в логах", isOn: $maskSecrets)
                Text("Маскируются ключи AWS, токены GitHub/GitLab/Slack, `password=…`, `token=…`, заголовки Authorization, пароль в URL и блоки приватных ключей. Это только эвристика, не универсальная очистка: пароль, введённый в программе без эха, не попадает в лог, но секреты в нестандартном формате будут записаны как есть. Запись сырого вывода терминала включается переключателем выше. Для ввода паролей используйте кнопку «Пауза лога» в терминале.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Исключить логи из резервных копий (Time Machine)", isOn: $excludeFromBackup)
            }
        }
        .formStyle(.grouped)
        .onChange(of: excludeFromBackup) { LogStore.shared.prepareRoot() }
    }
}

struct SecuritySettingsView: View {
    @AppStorage(KeychainSettings.requireUserPresenceKey) private var requireUserPresence = false
    @AppStorage(TrafficProbe.enabledKey) private var trafficProbeEnabled = true
    @State private var message: String?

    private var protectedKeychain: Bool { KeychainStore.currentBacking == .dataProtection }

    var body: some View {
        Form {
            Section("Хранилище ключей") {
                LabeledContent("Режим") {
                    Text(protectedKeychain ? "Data protection keychain" : "Связка ключей входа (login)")
                }
                Text(protectedKeychain
                    ? "Приватные ключи привязаны к подписи приложения и доступны только на этом Mac при разблокированном экране."
                    : "Сборка подписана без Team ID (ad-hoc), поэтому используется связка ключей входа: другие программы могут получить доступ к ключам после подтверждения. Data protection keychain включается автоматически для сборки, подписанной вашим Team ID (см. Config/Local.xcconfig.example), существующие ключи при этом переносятся сами.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Подтверждение доступа") {
                Toggle("Требовать Touch ID или пароль для чтения ключей", isOn: $requireUserPresence)
                    .disabled(!protectedKeychain)
                Text("Выключено по умолчанию: приложение читает ключ при каждом SSH-подключении, поэтому запросы будут частыми. Работает только с data protection keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if protectedKeychain {
                    HStack {
                        Button("Применить к сохранённым ключам") {
                            let count = KeychainStore.shared.reprotectAll()
                            message = "Обновлено ключей: \(count)."
                        }
                        if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }

            Section("Внешняя проверка цепочки") {
                Toggle("Проверять внешний IP цепочки", isOn: $trafficProbeEnabled)
                Text("Проверка — отдельный HTTPS-запрос на https://www.cloudflare.com/cdn-cgi/trace через локальный SOCKS-порт. Пользовательский трафик для неё не используется. Cloudflare видит адрес выхода цепочки и время запроса; логин, пароль и содержимое соединений не отправляются. Выключите переключатель, чтобы приложение не обращалось к этому адресу.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
