import Foundation
import SwiftData

/// Inserts a few harmless starter snippets on first launch.
enum SnippetSeeder {
    private static let key = "snippets.seeded.v1"

    static let defaults: [(name: String, command: String)] = [
        ("Аптайм и нагрузка", "uptime"),
        ("Свободное место на дисках", "df -h"),
        ("Память", "free -h"),
        ("Топ процессов по CPU", "ps aux --sort=-%cpu | head -15"),
        ("Docker: все контейнеры", "docker ps -a"),
        ("Доступные обновления (apt)", "apt list --upgradable 2>/dev/null | head -50"),
        ("Последние входы", "last -n 10"),
        ("Журнал sshd", "journalctl -u ssh -u sshd -n 50 --no-pager"),
    ]

    @MainActor
    static func seedIfNeeded(context: ModelContext, defaults store: UserDefaults = .standard) {
        guard !store.bool(forKey: key) else { return }
        store.set(true, forKey: key)
        let existing = (try? context.fetchCount(FetchDescriptor<CommandSnippet>())) ?? 0
        guard existing == 0 else { return }
        for item in Self.defaults {
            context.insert(CommandSnippet(name: item.name, command: item.command))
        }
        try? context.save()
    }
}
