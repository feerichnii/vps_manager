import AppKit
import SwiftUI

struct LogsView: View {
    @Environment(AppServices.self) private var services
    let server: Server

    @State private var files: [LogFileInfo] = []
    @State private var selection: LogFileInfo.ID?
    @State private var content = ""
    @State private var query = ""
    @State private var searchAll = false
    @State private var matches: [LogMatch] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var fileToDelete: LogFileInfo?

    private var selectedFile: LogFileInfo? { files.first { $0.id == selection } }

    var body: some View {
        HSplitView {
            List(files, selection: $selection) { file in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Image(systemName: file.kind == .session ? "terminal" : "play.rectangle")
                        Text(file.kind.title)
                        Spacer()
                        Text(Format.bytes(UInt64(max(0, file.size))))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(file.date.formatted(date: .abbreviated, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .tag(file.id)
                .contextMenu {
                    Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                    Button("Удалить", role: .destructive) { fileToDelete = file }
                }
            }
            .scrollContentBackground(.hidden)
            .frame(minWidth: 220, idealWidth: 260)
            .overlay {
                if files.isEmpty {
                    ContentUnavailableView(
                        "Логов пока нет",
                        systemImage: "doc.text",
                        description: Text("Логи появляются после терминальных сессий и запуска команд.")
                    )
                }
            }

            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Поиск", text: $query)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Во всех логах сервера", isOn: $searchAll)
                        .toggleStyle(.checkbox)
                    Button {
                        refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Обновить")
                }
                .padding(8)
                Divider()

                if searchAll && !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    List(matches) { match in
                        Button {
                            selection = match.file.id
                            searchAll = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(match.file.kind.title) · \(match.file.date.formatted(date: .abbreviated, time: .standard)) · строка \(match.lineNumber)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(match.line).font(.body.monospaced()).lineLimit(2)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .scrollContentBackground(.hidden)
                    .overlay {
                        if matches.isEmpty {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                } else if selectedFile != nil {
                    LogTextView(text: content, query: query)
                } else {
                    ContentUnavailableView("Выберите лог", systemImage: "doc.text")
                }
            }
            .frame(minWidth: 400)
        }
        .onAppear(perform: refresh)
        .onChange(of: selection) { _, _ in loadSelected() }
        .onChange(of: query) { _, _ in if searchAll { runSearch() } }
        .onChange(of: searchAll) { _, _ in if searchAll { runSearch() } }
        .confirmationDialog(
            "Удалить лог?",
            isPresented: Binding(get: { fileToDelete != nil }, set: { if !$0 { fileToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                if let file = fileToDelete {
                    services.logStore.delete(file)
                    if selection == file.id { selection = nil }
                    refresh()
                }
                fileToDelete = nil
            }
        }
    }

    private func refresh() {
        files = services.logStore.list(for: server.config)
        if selection == nil { selection = files.first?.id }
        loadSelected()
        if searchAll { runSearch() }
    }

    private func loadSelected() {
        guard let file = selectedFile else {
            content = ""
            return
        }
        content = services.logStore.read(file.url)
    }

    private func runSearch() {
        let config = server.config
        let store = services.logStore
        let q = query
        searchTask?.cancel()
        searchTask = Task {
            // Wait for a pause in typing; a newer query cancels this one, so an old result never replaces a new one.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let result = await Task.detached { store.search(q, in: config) }.value
            guard !Task.isCancelled else { return }
            matches = result
        }
    }
}

/// Read-only monospaced text with optional "grep" filtering and match highlighting.
struct LogTextView: NSViewRepresentable {
    let text: String
    let query: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        let needle = query.trimmingCharacters(in: .whitespaces)
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.textColor,
        ]

        let shown: String
        if needle.isEmpty {
            shown = text
        } else {
            var kept: [String] = []
            var number = 0
            text.enumerateLines { line, _ in
                number += 1
                if line.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    kept.append("\(number): \(line)")
                }
            }
            shown = kept.isEmpty ? "Ничего не найдено" : kept.joined(separator: "\n")
        }

        let attributed = NSMutableAttributedString(string: shown, attributes: base)
        if !needle.isEmpty {
            var range = shown.startIndex..<shown.endIndex
            while let found = shown.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: range) {
                attributed.addAttribute(
                    .backgroundColor,
                    value: NSColor.systemYellow.withAlphaComponent(0.5),
                    range: NSRange(found, in: shown)
                )
                range = found.upperBound..<shown.endIndex
            }
        }
        textView.textStorage?.setAttributedString(attributed)
        if needle.isEmpty { textView.scrollToEndOfDocument(nil) } else { textView.scrollToBeginningOfDocument(nil) }
    }
}
