import SwiftUI

enum AppInfo {
    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    static let repositoryURL = URL(string: "https://github.com/feerichnii/vps_manager")!

    /// Bundled text file (`LICENSE`, `THIRD_PARTY_NOTICES.md`); nil if the resource is missing from the bundle.
    static func resourceText(_ name: String, extension ext: String?, bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: name, withExtension: ext) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

struct AboutSettingsView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
            Text("VPS Manager").font(.title.bold())
            Text("Версия \(AppInfo.version)").foregroundStyle(.secondary)
            Text("Нативный менеджер VPS для macOS: SSH-терминал, мониторинг, Docker, ключи и команды сразу для нескольких серверов.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            Link("Исходный код на GitHub", destination: AppInfo.repositoryURL)
            Divider().frame(maxWidth: 380)
            Text("Распространяется по лицензии MIT. Сторонние компоненты и их лицензии перечислены во вкладке «Лицензии».")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LicensesView: View {
    private let license = AppInfo.resourceText("LICENSE", extension: nil)
    private let notices = AppInfo.resourceText("THIRD_PARTY_NOTICES", extension: "md")

    var body: some View {
        ScrollView {
            Text(verbatim: [license, notices].compactMap { $0 }.joined(separator: "\n\n———\n\n").nonEmpty
                ?? "Файлы лицензий не найдены в пакете приложения. Тексты есть в репозитории: LICENSE и THIRD_PARTY_NOTICES.md.")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
