import AppKit
import SwiftUI

/// Shown instead of the main window when the data store could not be opened or migrated.
/// Nothing has been written over the user's data at this point.
struct StorageRecoveryView: View {
    let reason: String
    let location: URL
    let retry: () -> Void
    let importBackup: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Не удалось открыть данные приложения", systemImage: "externaldrive.badge.exclamationmark")
                .font(.title2.weight(.semibold))
            Text(reason)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("Приложение не создавало новую пустую базу и ничего не удаляло. Серверы, ключи и цепочка не трогались; ключи по-прежнему лежат в связке ключей macOS.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(location.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                Button("Повторить", action: retry)
                    .keyboardShortcut(.defaultAction)
                Button("Показать в Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([location])
                }
                Button("Открыть резервную копию…", action: chooseBackup)
            }
            Text("Резервная копия — файл .store из Time Machine или прежний ~/Library/Application Support/default.store. Текущий файл, если он есть, будет переименован, а не удалён. Подробнее: docs/RECOVERY.md.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(32)
        .frame(minWidth: 560, maxWidth: 720, minHeight: 360, alignment: .topLeading)
    }

    private func chooseBackup() {
        let panel = NSOpenPanel()
        panel.title = "Резервная копия базы VPS Manager"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = location.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importBackup(url)
    }
}
