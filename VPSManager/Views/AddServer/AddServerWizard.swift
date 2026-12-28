import SwiftData
import SwiftUI

struct AddServerWizard: View {
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SSHKeyRecord.name) private var keys: [SSHKeyRecord]

    var onAdded: (Server) -> Void

    @State private var model: AddServerModel?
    @State private var confirmHardening = false
    @State private var prohibitRootPassword = false

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                ProgressView()
            }
        }
        .frame(width: 560)
        .onAppear {
            if model == nil { model = AddServerModel(services: services) }
        }
    }

    @ViewBuilder
    private func content(_ model: AddServerModel) -> some View {
        switch model.phase {
        case .form:
            form(model)
        case .working:
            progress(model)
        case .success(let server):
            success(model, server: server)
        case .failed(let message):
            failure(model, message: message)
        }
    }

    // MARK: Form

    private func form(_ model: AddServerModel) -> some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            Form {
                Section("Сервер") {
                    if !model.configHosts.isEmpty {
                        Menu {
                            ForEach(model.configHosts) { configHost in
                                Button("\(configHost.alias) — \(configHost.user.map { "\($0)@" } ?? "")\(configHost.address)") {
                                    model.apply(configHost)
                                }
                            }
                        } label: {
                            Label("Заполнить из ~/.ssh/config", systemImage: "doc.text.magnifyingglass")
                        }
                        if let note = model.configNote {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    TextField("Название", text: $model.name, prompt: Text("необязательно, по умолчанию — адрес"))
                    TextField("Адрес", text: $model.host, prompt: Text("IP или домен"))
                    TextField("Порт SSH", text: $model.portText)
                    TextField("Пользователь", text: $model.username)
                    Picker("Первый вход", selection: $model.loginMethod) {
                        Text("По паролю").tag(AddServerModel.LoginMethod.password)
                        Text("По ключу, который уже есть на сервере").tag(AddServerModel.LoginMethod.key)
                    }
                    if model.loginMethod == .password {
                        SecureField("Пароль", text: $model.password)
                    }
                    Toggle("Режим совместимости (старый сервер)", isOn: $model.compatibilityMode)
                        .help("Разрешает устаревшие алгоритмы SSH: SHA-1 ssh-rsa, DH group14, AES-CTR. Включайте, только если без этого не подключается.")
                    Text(model.loginMethod == .password
                        ? "Пароль нужен один раз — чтобы установить ключ. Он нигде не сохраняется."
                        : "Для серверов, где вход по паролю отключён. Ключ должен быть в приложении и в authorized_keys на сервере.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("SSH-ключ для дальнейшего входа") {
                    if model.loginMethod == .key, keys.isEmpty {
                        Text("В приложении пока нет ключей. Импортируйте свой в разделе «SSH-ключи» → «Ключи macOS».")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Ключ", selection: $model.keyChoice) {
                            Text(model.loginMethod == .key ? "Не выбран" : "Создать новый (ed25519)")
                                .tag(AddServerModel.KeyChoice.generate)
                            ForEach(keys) { key in
                                Text("\(key.name) · \(key.typeLabel)").tag(AddServerModel.KeyChoice.existing(key.id))
                            }
                        }
                    }
                    if model.loginMethod == .password, case .generate = model.keyChoice {
                        TextField("Название ключа", text: $model.newKeyName, prompt: Text(model.cleanName))
                    }
                }
                if let error = model.formError, !model.host.isEmpty || !model.password.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }
                Button("Подключиться") { model.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.formError != nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
    }

    // MARK: Progress

    private static let stepTitles = [
        "Подключение и проверка ключа сервера",
        "Установка SSH-ключа",
        "Проверка входа по ключу",
        "Сохранение сервера",
    ]

    private func progress(_ model: AddServerModel) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Добавление сервера").font(.title3.bold())

            if let challenge = model.pendingHostKey {
                HostKeyConfirmation(challenge: challenge) { model.resolveHostKey($0) }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(Self.stepTitles.enumerated()), id: \.offset) { index, title in
                        HStack(spacing: 10) {
                            stepIcon(model, index: index)
                            Text(title)
                                .foregroundStyle(model.completedSteps.contains(index) ? .primary : .secondary)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Отмена") { model.cancel() }
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private func stepIcon(_ model: AddServerModel, index: Int) -> some View {
        if model.completedSteps.contains(index) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        } else if isCurrent(model, index: index) {
            ProgressView().controlSize(.small).frame(width: 16, height: 16)
        } else {
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }

    private func isCurrent(_ model: AddServerModel, index: Int) -> Bool {
        switch (model.currentStep, index) {
        case (.connecting, 0), (.installingKey, 1), (.verifyingKey, 2): true
        default: false
        }
    }

    // MARK: Success

    private func success(_ model: AddServerModel, server: Server) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Сервер «\(server.name)» добавлен", systemImage: "checkmark.seal.fill")
                .font(.title3.bold())
                .foregroundStyle(.green)
            Text("SSH-ключ установлен, вход по ключу проверен. Дальше приложение заходит на сервер только по ключу.")

            SectionCard(title: "Отключить вход по паролю (рекомендуется)") {
                Text("Запретит PasswordAuthentication в sshd_config: перебор паролей станет невозможен. Перед изменением делается резервная копия, конфиг проверяется командой sshd -t, затем проверяются действующие значения (с учётом Match и drop-in файлов), а после перезагрузки вход по ключу проверяется отдельным соединением; при неудаче конфигурация возвращается автоматически. Нужен root или sudo без пароля.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Также запретить пароль для root (PermitRootLogin prohibit-password)", isOn: $prohibitRootPassword)
                    .toggleStyle(.checkbox)
                    .disabled(model.hardeningState == .running)
                switch model.hardeningState {
                case .idle:
                    Button("Отключить вход по паролю…") { confirmHardening = true }
                case .running:
                    HStack { ProgressView().controlSize(.small); Text("Применяю…") }
                case .done(let report):
                    Label("Вход по паролю отключён", systemImage: "lock.fill").foregroundStyle(.green)
                    Text(report).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Button("Повторить…") { confirmHardening = true }
                }
            }

            HStack {
                Spacer()
                Button("Готово") {
                    onAdded(server)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.hardeningState == .running)
            }
        }
        .padding(20)
        .confirmationDialog(
            "Отключить вход по паролю на «\(server.name)»?",
            isPresented: $confirmHardening,
            titleVisibility: .visible
        ) {
            Button("Отключить", role: .destructive) { model.disablePasswordLogin(for: server, prohibitRootPassword: prohibitRootPassword) }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("После этого на сервер можно будет войти только по SSH-ключу. Убедитесь, что ключ сохранён.")
        }
    }

    // MARK: Failure

    private func failure(_ model: AddServerModel, message: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Не удалось добавить сервер", systemImage: "xmark.octagon.fill")
                .font(.title3.bold())
                .foregroundStyle(.red)
            Text(message).textSelection(.enabled)
            HStack {
                Spacer()
                Button("Закрыть") { dismiss() }
                Button("Назад к форме") { model.backToForm() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

/// Inline host-key confirmation used inside the wizard.
struct HostKeyConfirmation: View {
    let challenge: HostKeyChallenge
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Подтвердите ключ сервера", systemImage: "lock.shield").font(.headline)
            if let warning = challenge.warning {
                NoticeBanner(health: .warning, title: "Ключ отличается от known_hosts", message: warning)
            }
            Text("Сервер \(challenge.host):\(challenge.port) предъявил ключ. Сверьте отпечаток с панелью хостинга или с выводом ssh-keygen -lf на сервере, прежде чем отправлять пароль.")
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Тип: \(challenge.keyType)").font(.caption)
                Text(challenge.fingerprint).font(.body.monospaced()).textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Отклонить", role: .cancel) { onDecision(false) }
                Button("Доверять и продолжить") { onDecision(true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
