import Observation
import SwiftUI

/// What macOS already has for SSH: keys in `~/.ssh`, the running ssh-agent and `known_hosts`. Read-only.
@MainActor
@Observable
final class SystemKeysModel {
    enum AgentState {
        case loading
        case unavailable(String)
        case ready(socket: String, identities: [AgentIdentity])
    }

    var keys: [SystemKey] = []
    var imported: Set<String> = []
    var knownHosts: [KnownHostEntry] = []
    var agent: AgentState = .loading

    func reload(keyManager: KeyManager) {
        keys = SystemKeyScanner.scan()
        imported = keyManager.importedFingerprints()
        knownHosts = KnownHostsFile.load().entries
        agent = .loading
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> AgentState in
                guard let socket = SSHAgentClient.defaultSocketPath() else {
                    return .unavailable(SSHAgentError.noSocket.localizedDescription)
                }
                do {
                    return .ready(socket: socket, identities: try SSHAgentClient.listIdentities(socketPath: socket))
                } catch {
                    return .unavailable(error.localizedDescription)
                }
            }.value
            agent = result
        }
    }

    func isImported(_ key: SystemKey) -> Bool {
        key.fingerprint.map(imported.contains) ?? false
    }
}

enum SystemKeysTab: String, CaseIterable, Identifiable {
    case keys = "Ключи в ~/.ssh"
    case agent = "ssh-agent"
    case knownHosts = "Доверенные серверы"
    var id: Self { self }
}

struct SystemKeysSheet: View {
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    var onImported: (SSHKeyRecord) -> Void

    init(initialTab: SystemKeysTab = .keys, onImported: @escaping (SSHKeyRecord) -> Void) {
        _tab = State(initialValue: initialTab)
        self.onImported = onImported
    }

    @State private var model = SystemKeysModel()
    @State private var tab: SystemKeysTab
    @State private var importTarget: SystemKey?
    @AppStorage(SystemKnownHosts.defaultsKey) private var trustKnownHosts = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Раздел", selection: $tab) {
                    ForEach(SystemKeysTab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 440)
                Spacer()
                Button { model.reload(keyManager: services.keyManager) } label: {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
                Button("Готово") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.spacing) {
                    Text("Приложение только читает эти данные и ничего в них не меняет. Приватные ключи копируются в собственное хранилище только по вашей кнопке «Импортировать».")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    switch tab {
                    case .keys: keysTab
                    case .agent: agentTab
                    case .knownHosts: knownHostsTab
                    }
                }
                .padding([.horizontal, .bottom], 16)
            }
        }
        .frame(width: 760, height: 580)
        .onAppear { model.reload(keyManager: services.keyManager) }
        .sheet(item: $importTarget) { target in
            ImportKeySheet(initialURL: target.url) { key in
                model.reload(keyManager: services.keyManager)
                onImported(key)
            }
        }
    }

    // MARK: ~/.ssh

    @ViewBuilder
    private var keysTab: some View {
        SectionCard(title: "Приватные ключи", systemImage: "key.horizontal") {
            if model.keys.isEmpty {
                PanelEmptyState(
                    title: "Ключей не найдено",
                    message: "В ~/.ssh нет приватных ключей в формате OpenSSH.",
                    systemImage: "key.horizontal"
                )
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.keys.enumerated()), id: \.element.id) { index, key in
                        if index > 0 { Divider().padding(.vertical, 8) }
                        keyRow(key)
                    }
                }
            }
        }
    }

    private func keyRow(_ key: SystemKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "key.horizontal")
                .foregroundStyle(Theme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(key.fileName).font(.body.weight(.medium))
                    StatusPill(text: key.typeLabel, health: .neutral)
                    if key.isEncrypted == true {
                        StatusPill(text: "Защищён паролем", health: .neutral)
                    }
                    if model.isImported(key) {
                        StatusPill(text: "Уже в приложении", health: .normal)
                    }
                }
                if let fingerprint = key.fingerprint {
                    Text(fingerprint)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let comment = key.comment {
                    Text(comment).font(.caption).foregroundStyle(.secondary)
                }
                if let reason = key.unsupportedReason {
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(Health.warning.color)
                }
            }
            Spacer(minLength: 12)
            if key.isImportable, !model.isImported(key) {
                ToneButton(title: "Импортировать…", systemImage: "square.and.arrow.down") { importTarget = key }
            }
        }
    }

    // MARK: ssh-agent

    @ViewBuilder
    private var agentTab: some View {
        switch model.agent {
        case .loading:
            SectionCard(title: "ssh-agent", systemImage: "person.badge.key") {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Запрашиваю список ключей у агента…").foregroundStyle(.secondary)
                }
            }
        case .unavailable(let reason):
            SectionCard(title: "ssh-agent", systemImage: "person.badge.key") {
                PanelEmptyState(
                    title: "Агент недоступен",
                    message: reason,
                    systemImage: "person.badge.key",
                    health: .warning
                )
            }
        case .ready(let socket, let identities):
            SectionCard(title: "Ключи в ssh-agent", systemImage: "person.badge.key") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Сокет: \(socket)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if identities.isEmpty {
                        PanelEmptyState(
                            title: "В агенте нет ключей",
                            message: "Добавить ключ можно командой ssh-add --apple-use-keychain <файл>.",
                            systemImage: "key.slash"
                        )
                    } else {
                        ForEach(Array(identities.enumerated()), id: \.element.id) { index, identity in
                            if index > 0 { Divider() }
                            agentRow(identity)
                        }
                    }
                    Text("Вход на серверы выполняется ключами из приложения: библиотека SSH не умеет подписывать через агента. Если у ключа из агента есть файл в ~/.ssh, его можно импортировать.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func agentRow(_ identity: AgentIdentity) -> some View {
        let file = model.keys.first { $0.fingerprint == identity.fingerprint }
        let inApp = model.imported.contains(identity.fingerprint)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "key.horizontal")
                .foregroundStyle(Theme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(identity.comment.isEmpty ? "Без комментария" : identity.comment)
                        .font(.body.weight(.medium))
                    StatusPill(text: identity.typeLabel, health: .neutral)
                    if inApp {
                        StatusPill(text: "Уже в приложении", health: .normal)
                    }
                }
                Text(identity.fingerprint)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let file, !inApp {
                    Text("Файл ключа: \(file.fileName)").font(.caption).foregroundStyle(.secondary)
                } else if file == nil, !inApp {
                    Text("Файла ключа в ~/.ssh нет (аппаратный ключ или загружен из другого места).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            if let file, file.isImportable, !inApp {
                ToneButton(title: "Импортировать…", systemImage: "square.and.arrow.down") { importTarget = file }
            }
        }
    }

    // MARK: known_hosts

    @ViewBuilder
    private var knownHostsTab: some View {
        SectionCard(title: "Параметры", systemImage: "checkmark.shield") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Доверять серверам из ~/.ssh/known_hosts", isOn: $trustKnownHosts)
                Text("Если ключ сервера уже записан в known_hosts и совпадает, приложение не спрашивает подтверждение. Если записан другой ключ, вы увидите предупреждение. Ключи с пометкой @revoked отклоняются.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        SectionCard(title: "Записи known_hosts (\(model.knownHosts.count))", systemImage: "server.rack") {
            if model.knownHosts.isEmpty {
                PanelEmptyState(
                    title: "Записей нет",
                    message: "Файл ~/.ssh/known_hosts пуст или не найден.",
                    systemImage: "server.rack"
                )
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(model.knownHosts.prefix(300).enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.displayHost)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(entry.isHashed ? .secondary : .primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                StatusPill(text: SystemSSH.keyTypeLabel(entry.key.type), health: .neutral)
                                if entry.marker == .revoked {
                                    StatusPill(text: "Отозван", health: .critical)
                                }
                            }
                            Text(entry.key.fingerprint)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if model.knownHosts.count > 300 {
                        Text("Показаны первые 300 записей.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
