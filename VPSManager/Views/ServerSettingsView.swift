import SwiftData
import SwiftUI

struct ServerSettingsView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.modelContext) private var context
    @Query(sort: \SSHKeyRecord.name) private var keys: [SSHKeyRecord]

    @Bindable var server: Server

    @State private var confirmDelete = false
    @State private var confirmResetHostKey = false
    @State private var confirmHardening = false
    @State private var hardeningMessage: String?
    @State private var hardeningRunning = false
    @State private var prohibitRootPassword = false
    @State private var errorMessage: String?
    @State private var agentIdentities: [AgentIdentity] = []
    @State private var agentError: String?

    private func setAgentKey(_ fingerprint: String?) {
        server.agentKeyFingerprint = fingerprint
        try? context.save()
        let id = server.id
        Task { await services.pool.forget(id) }
    }

    private func loadAgentIdentities() async {
        do {
            let identities = try await Task.detached { try SSHAgentClient.listIdentities() }.value
            agentIdentities = identities
            agentError = identities.isEmpty ? "В агенте нет ключей (ssh-add -l)." : nil
        } catch {
            agentIdentities = []
            agentError = error.localizedDescription
        }
    }

    private var key: SSHKeyRecord? { keys.first { $0.id == server.keyID } }

    private let intervals = [5, 10, 15, 30, 60, 120, 300]
    @State private var logRefresh = 0

    var body: some View {
        Form {
            Section("Сервер") {
                TextField("Название", text: $server.name)
                LabeledContent("Адрес", value: server.config.address)
                LabeledContent("Добавлен", value: server.createdAt.formatted(date: .abbreviated, time: .shortened))
            }

            Section("Мониторинг") {
                Toggle("Опрашивать, пока приложение запущено", isOn: $server.monitoringEnabled)
                Picker("Интервал опроса", selection: $server.monitoringInterval) {
                    ForEach(intervals, id: \.self) { seconds in
                        Text(seconds < 60 ? "\(seconds) с" : "\(seconds / 60) мин").tag(seconds)
                    }
                }
                .disabled(!server.monitoringEnabled)
            }

            Section("Логи") {
                Toggle("Записывать логи этого сервера", isOn: Binding(
                    get: { !LogSettings.load().disabledServers.contains(server.id) },
                    set: { LogSettings.setLogging($0, for: server.id); logRefresh += 1 }
                ))
                .id(logRefresh)
                Text("Логи содержат вывод терминала и команд и лежат на диске в открытом виде (права только для вас). Общие настройки хранения и маскирования секретов: «VPS Manager → Настройки».")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Безопасность") {
                Picker("Способ входа", selection: Binding(
                    get: { server.agentKeyFingerprint },
                    set: { setAgentKey($0) }
                )) {
                    Text("Ключ приложения").tag(String?.none)
                    ForEach(agentIdentities.filter { AgentAuthentication.isSupported(keyType: $0.info.type) }) { identity in
                        Text("ssh-agent: \(identity.comment.isEmpty ? identity.fingerprint : identity.comment) · \(identity.typeLabel)")
                            .tag(Optional(identity.fingerprint))
                    }
                    if let current = server.agentKeyFingerprint, !agentIdentities.contains(where: { $0.fingerprint == current }) {
                        Text("ssh-agent: ключ не найден (\(current.prefix(18))…)").tag(Optional(current))
                    }
                }
                HStack {
                    Button("Обновить список ключей агента") { Task { await loadAgentIdentities() } }
                    if let agentError {
                        Text(agentError).font(.caption).foregroundStyle(Health.warning.color)
                    }
                }
                if server.agentKeyFingerprint != nil {
                    Text("Закрытый ключ остаётся в ssh-agent: приложение просит агент только подписать запрос входа. Поддерживаются ed25519 и ECDSA; RSA через агент не поддерживается. Если агент требует Touch ID или подтверждение, подключение ждёт до 30 секунд. Ротация и отключение пароля работают как обычно, но ключ на сервере устанавливать нужно самому (ssh-copy-id).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("SSH-ключ", value: key.map { "\($0.name) · \($0.typeLabel)" } ?? "не найден")
                    if let key {
                        LabeledContent("Отпечаток ключа") {
                            Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                LabeledContent("Host key сервера") {
                    if let line = server.hostKey, let info = try? OpenSSHPublicInfo(authorizedKeysLine: line) {
                        Text(info.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    } else if server.hostKey != nil {
                        Text("повреждён — сбросьте и подтвердите заново").foregroundStyle(Health.warning.color)
                    } else {
                        Text("не сохранён").foregroundStyle(.secondary)
                    }
                }
                Button("Сбросить host key…") { confirmResetHostKey = true }
                    .disabled(server.hostKey == nil)
                Text("Сбрасывайте только если сервер переустановили: при следующем подключении отпечаток нужно будет подтвердить заново.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Режим совместимости (устаревшие алгоритмы)", isOn: $server.compatibilityMode)
                Text("Включайте только для очень старых серверов или RSA-ключей: разрешаются SHA-1 ssh-rsa, DH group14 и AES-CTR. Это расширяет поверхность атак на понижение алгоритмов. Эти алгоритмы включаются на уровне процесса, поэтому после первого такого подключения они остаются доступными до перезапуска приложения.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Также запретить пароль для root (PermitRootLogin prohibit-password)", isOn: $prohibitRootPassword)
                if prohibitRootPassword, server.username == "root" {
                    Text("Вы подключены как root: вход root по ключу продолжит работать, перестанет работать только пароль.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Отключить вход по паролю…") { confirmHardening = true }
                        .disabled(hardeningRunning)
                    if hardeningRunning { ProgressView().controlSize(.small) }
                }
                if let hardeningMessage {
                    Text(hardeningMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }

            Section {
                Button("Удалить сервер…", role: .destructive) { confirmDelete = true }
                Text("Сервер удаляется только из приложения. Ключ на самом сервере остаётся (его можно отозвать в разделе «SSH-ключи»). Логи на диске сохраняются.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await loadAgentIdentities() }
        .onChange(of: server.name) { _, _ in try? context.save() }
        .onChange(of: server.monitoringEnabled) { _, _ in try? context.save() }
        .onChange(of: server.monitoringInterval) { _, _ in try? context.save() }
        .onChange(of: server.compatibilityMode) { _, _ in
            try? context.save()
            let id = server.id
            Task { await services.pool.forget(id) }
        }
        .confirmationDialog("Сбросить host key?", isPresented: $confirmResetHostKey, titleVisibility: .visible) {
            Button("Сбросить", role: .destructive) {
                server.hostKey = nil
                try? context.save()
                let id = server.id
                Task { await services.pool.forget(id) }
            }
        } message: {
            Text("Соединения будут закрыты. При следующем подключении потребуется подтвердить отпечаток.")
        }
        .confirmationDialog(
            "Отключить вход по паролю на «\(server.name)»?",
            isPresented: $confirmHardening,
            titleVisibility: .visible
        ) {
            Button("Отключить", role: .destructive, action: disablePassword)
        } message: {
            Text("Будет изменён sshd_config (резервная копия, sshd -t, проверка действующих значений с учётом Match, пробный вход отдельным соединением и откат при неудаче). Нужен root или sudo без пароля.")
        }
        .confirmationDialog("Удалить сервер «\(server.name)»?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive, action: delete)
        }
        .errorAlert(message: $errorMessage)
    }

    private func disablePassword() {
        hardeningRunning = true
        hardeningMessage = nil
        let config = server.config
        let prohibitRoot = prohibitRootPassword
        Task {
            defer { hardeningRunning = false }
            do {
                hardeningMessage = try await PasswordAuthHardening.disable(
                    on: config, using: services.pool, options: .init(prohibitRootPassword: prohibitRoot)
                )
            } catch {
                errorMessage = describe(error)
            }
        }
    }

    private func delete() {
        let id = server.id
        Task {
            await services.detach(serverID: id)
            for key in keys where key.installedOn.contains(id) {
                key.installedOn.removeAll { $0 == id }
            }
            context.delete(server)
            do { try context.save() } catch { errorMessage = describe(error) }
        }
    }
}
