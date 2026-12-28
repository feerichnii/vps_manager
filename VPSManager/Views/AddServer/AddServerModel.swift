import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class AddServerModel {
    enum KeyChoice: Hashable {
        case generate
        case existing(UUID)
    }

    /// How the app gets in for the first time.
    enum LoginMethod: Hashable {
        /// One-time password login that installs the key.
        case password
        /// The chosen key already works on the server (password login is disabled there).
        case key
    }

    enum Phase {
        case form
        case working
        case success(Server)
        case failed(String)
    }

    // Form
    var name = ""
    var host = ""
    var portText = "22"
    var username = "root"
    var password = ""
    var loginMethod: LoginMethod = .password
    var keyChoice: KeyChoice = .generate
    var newKeyName = ""
    var compatibilityMode = false

    /// Hosts from `~/.ssh/config` offered for quick fill.
    let configHosts: [SSHConfigHost]
    var configNote: String?

    // Progress
    var phase: Phase = .form
    var currentStep: ServerProvisioner.Step?
    var completedSteps: Set<Int> = []
    var pendingHostKey: HostKeyChallenge?

    // Success screen
    var hardeningState: HardeningState = .idle

    enum HardeningState: Equatable {
        case idle
        case running
        case done(String)
        case failed(String)
    }

    private var hostKeyContinuation: CheckedContinuation<Bool, Never>?
    private var task: Task<Void, Never>?

    private let services: AppServices
    private let context: ModelContext

    init(services: AppServices) {
        self.services = services
        self.context = services.container.mainContext
        self.configHosts = SSHConfigParser.load()
    }

    /// Fills the form from a `~/.ssh/config` entry and selects its `IdentityFile` if that key is already imported.
    func apply(_ configHost: SSHConfigHost) {
        name = configHost.alias
        host = configHost.address
        portText = String(configHost.port ?? 22)
        if let user = configHost.user { username = user }
        configNote = nil
        let records = (try? context.fetch(FetchDescriptor<SSHKeyRecord>())) ?? []
        for file in configHost.identityFiles {
            let url = SSHConfigParser.expand(identityFile: file)
            guard let fingerprint = SystemKeyScanner.inspect(url)?.fingerprint else { continue }
            if let record = records.first(where: { $0.fingerprint == fingerprint }) {
                keyChoice = .existing(record.id)
                loginMethod = .key
                configNote = "Выбран ключ «\(record.name)» — он указан в IdentityFile этого хоста."
                return
            }
            configNote = "Ключ \(url.lastPathComponent) из конфига ещё не импортирован. Импортируйте его в разделе «SSH-ключи» → «Ключи macOS»."
        }
    }

    // MARK: Validation

    var port: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(value) else { return nil }
        return value
    }

    var cleanHost: String { host.trimmingCharacters(in: .whitespaces) }
    var cleanName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? cleanHost : trimmed
    }

    var formError: String? {
        if cleanHost.isEmpty { return "Укажите адрес сервера." }
        if cleanHost.contains(where: { $0.isWhitespace }) { return "Адрес не должен содержать пробелов." }
        if port == nil { return "Порт должен быть числом от 1 до 65535." }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return "Укажите пользователя." }
        if loginMethod == .key {
            if case .generate = keyChoice { return "Выберите ключ, по которому на сервер уже можно войти." }
            return nil
        }
        if password.isEmpty { return "Введите пароль (он используется один раз и не сохраняется)." }
        if case .generate = keyChoice, effectiveKeyName.isEmpty { return "Укажите название нового ключа." }
        return nil
    }

    var effectiveKeyName: String {
        let trimmed = newKeyName.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? cleanName : trimmed
    }

    // MARK: Provisioning

    func start() {
        guard formError == nil, let port else { return }
        phase = .working
        currentStep = .connecting
        completedSteps = []

        let host = cleanHost
        let username = username.trimmingCharacters(in: .whitespaces)
        let password = password
        let choice = keyChoice
        let method = loginMethod
        let compatibility = compatibilityMode

        task = Task { [weak self] in
            guard let self else { return }
            do {
                // Prepare key material (not persisted until the server is verified).
                let material: KeyMaterial
                let publicLine: String
                let existingRecord: SSHKeyRecord?
                switch choice {
                case .generate:
                    let comment = "vpsmanager-\(self.effectiveKeyName)"
                    material = KeyMaterial.generateEd25519(comment: comment)
                    publicLine = try services.keyManager.publicKeyLine(for: material, name: self.effectiveKeyName)
                    existingRecord = nil
                case .existing(let id):
                    let records = try context.fetch(FetchDescriptor<SSHKeyRecord>())
                    guard let record = records.first(where: { $0.id == id }) else { throw KeyManagerError.notFound }
                    material = try services.keyManager.material(for: record)
                    publicLine = record.publicKey
                    existingRecord = record
                }

                var provisioner = ServerProvisioner()
                provisioner.knownHosts = services.knownHosts
                let output = try await provisioner.provision(
                    ServerProvisioner.Input(
                        host: host,
                        port: port,
                        username: username,
                        initialAuth: method == .key ? .key(material) : .password(password),
                        keyMaterial: material,
                        publicKeyLine: publicLine,
                        compatibilityMode: compatibility
                    ),
                    prompter: { [weak self] challenge in
                        await self?.askHostKey(challenge) ?? false
                    },
                    progress: { [weak self] step in
                        Task { @MainActor in self?.advance(to: step) }
                    }
                )
                try Task.checkCancellation()

                let server = try self.persist(
                    output: output,
                    host: host,
                    port: port,
                    username: username,
                    material: material,
                    existingRecord: existingRecord
                )
                self.password = ""
                self.completedSteps = [0, 1, 2, 3]
                self.currentStep = nil
                self.phase = .success(server)
            } catch is CancellationError {
                if !Task.isCancelled { self.phase = .form }
            } catch {
                // «Отмена» also refuses the pending fingerprint, which arrives here as an error: stay on the form.
                if Task.isCancelled { return }
                self.currentStep = nil
                self.phase = .failed(describe(error))
            }
        }
    }

    func cancel() {
        task?.cancel()
        resolveHostKey(false)
        phase = .form
        currentStep = nil
    }

    func backToForm() {
        phase = .form
    }

    private func advance(to step: ServerProvisioner.Step) {
        switch step {
        case .connecting: completedSteps = []
        case .installingKey: completedSteps = [0]
        case .verifyingKey: completedSteps = [0, 1]
        }
        currentStep = step
    }

    private func persist(
        output: ServerProvisioner.Output,
        host: String,
        port: Int,
        username: String,
        material: KeyMaterial,
        existingRecord: SSHKeyRecord?
    ) throws -> Server {
        let record: SSHKeyRecord
        if let existingRecord {
            record = existingRecord
        } else {
            record = try services.keyManager.store(material, name: effectiveKeyName)
        }
        let server = Server(
            name: cleanName,
            host: host,
            port: port,
            username: username,
            keyID: record.id,
            hostKey: output.hostKey,
            compatibilityMode: compatibilityMode
        )
        context.insert(server)
        if !record.installedOn.contains(server.id) { record.installedOn.append(server.id) }
        try context.save()
        return server
    }

    // MARK: Host key confirmation (inline in the wizard)

    private func askHostKey(_ challenge: HostKeyChallenge) async -> Bool {
        // The connection may reach this point after the user has already cancelled.
        guard case .working = phase else { return false }
        return await withCheckedContinuation { continuation in
            pendingHostKey = challenge
            hostKeyContinuation = continuation
        }
    }

    func resolveHostKey(_ accept: Bool) {
        pendingHostKey = nil
        hostKeyContinuation?.resume(returning: accept)
        hostKeyContinuation = nil
    }

    // MARK: Hardening

    func disablePasswordLogin(for server: Server, prohibitRootPassword: Bool = false) {
        hardeningState = .running
        let config = server.config
        Task {
            do {
                let report = try await PasswordAuthHardening.disable(
                    on: config, using: services.pool, options: .init(prohibitRootPassword: prohibitRootPassword)
                )
                hardeningState = .done(report)
            } catch {
                hardeningState = .failed(describe(error))
            }
        }
    }
}
