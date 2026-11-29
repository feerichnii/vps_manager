import AppKit
import SwiftData
import SwiftUI

/// Snippets + ad-hoc command runner. With `lockedServer` it targets a single server (server detail tab);
/// otherwise the user picks any number of servers.
struct CommandsView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.modelContext) private var context
    @Query(sort: \Server.name) private var servers: [Server]
    @Query(sort: \CommandSnippet.name) private var snippets: [CommandSnippet]

    var lockedServer: Server?

    @State private var runner: CommandRunner?
    @State private var selectedSnippetID: CommandSnippet.ID?
    @State private var name = ""
    @State private var command = ""
    @State private var selectedServerIDs: Set<UUID> = []
    @State private var timeout: TimeInterval = 120
    @State private var confirmRun = false
    @State private var canaryFirst = false
    @State private var confirmDelete = false
    @State private var errorMessage: String?

    private var targetServers: [Server] {
        if let lockedServer { return [lockedServer] }
        return servers.filter { selectedServerIDs.contains($0.id) }
    }

    /// Why the current command looks dangerous (only matters when it goes to several servers).
    private var dangerReasons: [String] {
        targetServers.count > 1 ? DangerousCommand.reasons(in: command) : []
    }

    private var canRun: Bool {
        !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !targetServers.isEmpty
            && !(runner?.isRunning ?? false)
    }

    var body: some View {
        HSplitView {
            snippetList
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)

            VStack(spacing: 0) {
                editor
                Divider()
                if let runner {
                    CommandResultsView(runner: runner)
                }
            }
            .frame(minWidth: 460)
        }
        .navigationTitle(lockedServer == nil ? "Команды" : "")
        .onAppear {
            if runner == nil { runner = CommandRunner(pool: services.pool, logStore: services.logStore) }
        }
        .onChange(of: selectedSnippetID) { _, id in
            guard let snippet = snippets.first(where: { $0.id == id }) else { return }
            name = snippet.name
            command = snippet.command
        }
        .confirmationDialog(
            dangerReasons.isEmpty
                ? "Запустить на \(targetServers.count) серверах?"
                : "Опасная команда на \(targetServers.count) серверах",
            isPresented: $confirmRun,
            titleVisibility: .visible
        ) {
            Button(dangerReasons.isEmpty ? "Запустить" : "Всё равно запустить", role: dangerReasons.isEmpty ? nil : .destructive, action: startRun)
        } message: {
            if dangerReasons.isEmpty {
                Text(targetServers.map(\.name).joined(separator: ", "))
            } else {
                Text("Найдено: \(dangerReasons.joined(separator: "; ")). Серверы: \(targetServers.map(\.name).joined(separator: ", ")). Для проверки можно включить «Сначала на одном сервере».")
            }
        }
        .confirmationDialog("Удалить сниппет?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive, action: deleteSnippet)
        }
        .errorAlert(message: $errorMessage)
    }

    // MARK: Snippets

    private var snippetList: some View {
        VStack(spacing: 0) {
            List(snippets, selection: $selectedSnippetID) { snippet in
                VStack(alignment: .leading, spacing: 2) {
                    Text(snippet.name)
                    Text(snippet.command)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .tag(snippet.id)
            }
            Divider()
            HStack {
                Button {
                    selectedSnippetID = nil
                    name = ""
                    command = ""
                } label: {
                    Label("Новый", systemImage: "plus")
                }
                Spacer()
                Button(role: .destructive) { confirmDelete = true } label: {
                    Image(systemName: "trash")
                }
                .disabled(selectedSnippetID == nil)
                .help("Удалить сниппет")
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
    }

    // MARK: Editor

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Название сниппета", text: $name)
                    .textFieldStyle(.roundedBorder)
                Button("Сохранить", action: saveSnippet)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                        || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(selectedSnippetID == nil ? "Сохранить как новый сниппет" : "Обновить сниппет")
            }

            TextEditor(text: $command)
                .font(.body.monospaced())
                .frame(minHeight: 80, maxHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .overlay(alignment: .topLeading) {
                    if command.isEmpty {
                        Text("Команда (можно несколько строк)…")
                            .foregroundStyle(.tertiary)
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }

            if lockedServer == nil {
                serverPicker
            }

            HStack {
                Picker("Таймаут", selection: $timeout) {
                    Text("30 с").tag(TimeInterval(30))
                    Text("2 мин").tag(TimeInterval(120))
                    Text("10 мин").tag(TimeInterval(600))
                    Text("30 мин").tag(TimeInterval(1800))
                }
                .frame(width: 170)
                if targetServers.count > 1 {
                    Toggle("Сначала на одном сервере", isOn: $canaryFirst)
                        .toggleStyle(.checkbox)
                        .help("Команда выполнится на первом выбранном сервере; на остальных запустится только если там код возврата 0")
                }
                Spacer()
                if runner?.isRunning == true {
                    ProgressView().controlSize(.small)
                    Button("Отменить всё") { runner?.cancelAll() }
                }
                Button {
                    if targetServers.count > 1 { confirmRun = true } else { startRun() }
                } label: {
                    Label("Запустить", systemImage: "play.fill")
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canRun)
            }
        }
        .padding(12)
    }

    private var serverPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Серверы").font(.subheadline.bold())
                Button("Все") { selectedServerIDs = Set(servers.map(\.id)) }
                Button("Ни одного") { selectedServerIDs = [] }
                Spacer()
            }
            .buttonStyle(.link)
            if servers.isEmpty {
                Text("Серверов пока нет.").foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading) {
                ForEach(servers) { server in
                    Toggle(server.name, isOn: Binding(
                        get: { selectedServerIDs.contains(server.id) },
                        set: { isOn in
                            if isOn { selectedServerIDs.insert(server.id) } else { selectedServerIDs.remove(server.id) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    // MARK: Actions

    private func startRun() {
        guard let runner else { return }
        let configs = targetServers.map(\.config)
        let text = command
        let seconds = timeout
        let mode: CommandRunner.Mode = canaryFirst && configs.count > 1 ? .canaryFirst : .all
        Task { await runner.run(text, on: configs, timeout: seconds, mode: mode) }
    }

    private func saveSnippet() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = selectedSnippetID, let snippet = snippets.first(where: { $0.id == id }) {
            snippet.name = trimmedName
            snippet.command = trimmedCommand
        } else {
            let snippet = CommandSnippet(name: trimmedName, command: trimmedCommand)
            context.insert(snippet)
            selectedSnippetID = snippet.id
        }
        do { try context.save() } catch { errorMessage = describe(error) }
    }

    private func deleteSnippet() {
        guard let id = selectedSnippetID, let snippet = snippets.first(where: { $0.id == id }) else { return }
        context.delete(snippet)
        selectedSnippetID = nil
        do { try context.save() } catch { errorMessage = describe(error) }
    }
}

struct CommandResultsView: View {
    let runner: CommandRunner

    var body: some View {
        if runner.items.isEmpty {
            ContentUnavailableView(
                "Результаты появятся здесь",
                systemImage: "text.alignleft",
                description: Text("Каждый запуск пишется в лог сервера.")
            )
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(runner.items) { item in
                        CommandResultCard(item: item) { runner.cancel(item.id) }
                    }
                }
                .padding(12)
            }
        }
    }
}

struct CommandResultCard: View {
    let item: CommandRunItem
    var onCancel: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                statusIcon
                Text(item.server.name).font(.headline)
                Text(item.server.address).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if case .finished(let result) = item.state {
                    Text("код \(result.exitCode) · \(String(format: "%.1f", result.duration)) с")
                        .font(.caption)
                        .foregroundStyle(result.succeeded ? Color.secondary : Color.red)
                }
                if item.state.isActive {
                    Button("Отмена", action: onCancel)
                        .buttonStyle(.borderless)
                }
                if let url = item.logURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .help("Показать лог в Finder")
                }
            }
            switch item.state {
            case .queued:
                Text("В очереди…").foregroundStyle(.secondary)
            case .running:
                ProgressView().controlSize(.small)
            case .cancelled:
                Text("Отменено.").foregroundStyle(.secondary)
            case .skipped(let reason):
                Text(reason).foregroundStyle(.secondary)
            case .failed(let message):
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            case .finished(let result):
                if !result.stdout.isEmpty {
                    OutputBlock(text: result.stdout, isError: false)
                }
                if !result.stderr.isEmpty {
                    OutputBlock(text: result.stderr, isError: true)
                }
                if result.stdout.isEmpty && result.stderr.isEmpty {
                    Text("Нет вывода").foregroundStyle(.secondary)
                }
                if result.truncated {
                    Text("Вывод обрезан.").font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch item.state {
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .running:
            ProgressView().controlSize(.small)
        case .cancelled, .skipped:
            Image(systemName: "slash.circle").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .finished(let result):
            Image(systemName: result.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.succeeded ? Color.green : Color.orange)
        }
    }
}

private struct OutputBlock: View {
    let text: String
    let isError: Bool

    var body: some View {
        Text(text.trimmingCharacters(in: .newlines))
            .font(.caption.monospaced())
            .foregroundStyle(isError ? Color.red : Color.primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.black.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
    }
}
