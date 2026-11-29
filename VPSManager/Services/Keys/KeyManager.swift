import Foundation
import Observation
import SwiftData

enum KeyManagerError: LocalizedError {
    case remoteFailed(String)
    case keyInUse([String])
    case activeKeyOnServer
    case sameKey
    case duplicate(String)
    case notFound

    var errorDescription: String? {
        switch self {
        case .remoteFailed(let output):
            "Команда на сервере завершилась с ошибкой: \(output.isEmpty ? "нет вывода" : output)"
        case .keyInUse(let servers):
            "Ключ используется для входа на серверы: \(servers.joined(separator: ", ")). Сначала замените его (ротация)."
        case .activeKeyOnServer:
            "Это ключ, по которому приложение входит на сервер. Его отзыв закроет доступ — сначала выполните ротацию на другой ключ."
        case .sameKey:
            "Этот ключ уже используется для входа на сервер."
        case .duplicate(let name):
            "Такой ключ уже есть в списке: «\(name)»."
        case .notFound:
            "Ключ не найден."
        }
    }
}

struct RotationResult {
    var oldKeyRevoked: Bool
    var warning: String?
}

/// Creates, imports, deletes keys and installs/revokes them on servers.
@MainActor
@Observable
final class KeyManager {
    private let context: ModelContext
    private let keychain: KeychainStore
    private let pool: SSHConnectionPool

    init(context: ModelContext, keychain: KeychainStore = .shared, pool: SSHConnectionPool) {
        self.context = context
        self.keychain = keychain
        self.pool = pool
    }

    // MARK: Create / import

    @discardableResult
    func generate(name: String) throws -> SSHKeyRecord {
        let material = KeyMaterial.generateEd25519(comment: "vpsmanager-\(sanitized(name))")
        return try store(material, name: name)
    }

    /// The `authorized_keys` line that will be stored for (and installed with) a key of this name.
    func publicKeyLine(for material: KeyMaterial, name: String) throws -> String {
        try material.publicInfo.authorizedKeysLine(comment: sanitized(name))
    }

    /// Persists a key (Keychain + SwiftData). Throws on duplicates.
    @discardableResult
    func store(_ material: KeyMaterial, name: String) throws -> SSHKeyRecord {
        let info = try material.publicInfo
        let fingerprint = info.fingerprint
        let existing = try context.fetch(FetchDescriptor<SSHKeyRecord>())
        if let dup = existing.first(where: { $0.fingerprint == fingerprint }) {
            throw KeyManagerError.duplicate(dup.name)
        }
        let id = UUID()
        try keychain.setKey(material, id: id)
        let comment = sanitized(name)
        let record = SSHKeyRecord(
            id: id,
            name: name,
            type: info.type,
            publicKey: info.authorizedKeysLine(comment: comment),
            fingerprint: fingerprint
        )
        context.insert(record)
        do {
            try context.save()
        } catch {
            try? keychain.deleteKey(id: id)
            throw error
        }
        return record
    }

    /// Imports an OpenSSH private key file (e.g. from `~/.ssh`).
    @discardableResult
    func importKey(from url: URL, name: String, passphrase: String?) throws -> SSHKeyRecord {
        let pem = try String(contentsOf: url, encoding: .utf8)
        let material = KeyMaterial(pem: pem, passphrase: (passphrase?.isEmpty ?? true) ? nil : passphrase)
        // Validates format, supported type and passphrase.
        _ = try material.makeAuthenticationFactory(username: "probe")
        return try store(material, name: name)
    }

    /// Whether the file at `url` is an encrypted OpenSSH key (so the UI can ask for a passphrase).
    func isEncrypted(fileAt url: URL) throws -> Bool {
        let pem = try String(contentsOf: url, encoding: .utf8)
        return try OpenSSHKeyParser.parsePrivateKey(pem: pem).isEncrypted
    }

    /// Private key candidates in `~/.ssh` (OpenSSH format, not `.pub`).
    func candidatesInSSHDirectory() -> [URL] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { $0.pathExtension != "pub" }
            .filter { url in
                guard let head = try? String(contentsOf: url, encoding: .utf8).prefix(40) else { return false }
                return head.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY")
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Fingerprints of keys already stored in the app (to mark system keys as imported).
    func importedFingerprints() -> Set<String> {
        let records = (try? context.fetch(FetchDescriptor<SSHKeyRecord>())) ?? []
        return Set(records.map(\.fingerprint))
    }

    func rename(_ key: SSHKeyRecord, to name: String) throws {
        key.name = name
        try context.save()
    }

    func delete(_ key: SSHKeyRecord) throws {
        let servers = try context.fetch(FetchDescriptor<Server>())
        let users = servers.filter { $0.keyID == key.id }.map(\.name)
        guard users.isEmpty else { throw KeyManagerError.keyInUse(users) }
        try keychain.deleteKey(id: key.id)
        context.delete(key)
        try context.save()
    }

    func material(for key: SSHKeyRecord) throws -> KeyMaterial {
        try keychain.key(id: key.id)
    }

    // MARK: Remote operations

    /// Installs the key into the server's `authorized_keys` (using the server's current login key).
    func install(_ key: SSHKeyRecord, on server: Server) async throws {
        let script = try AuthorizedKeys.installScript(publicKeyLine: key.publicKey)
        let result = try await pool.run(script, on: server.config, timeout: 20)
        guard result.succeeded else { throw KeyManagerError.remoteFailed(result.combinedOutput) }
        if !key.installedOn.contains(server.id) { key.installedOn.append(server.id) }
        try context.save()
    }

    /// Removes the key from the server's `authorized_keys`. Refuses to remove the key the app logs in with.
    func revoke(_ key: SSHKeyRecord, from server: Server) async throws {
        if server.keyID == key.id { throw KeyManagerError.activeKeyOnServer }
        let script = try AuthorizedKeys.revokeScript(publicKeyLine: key.publicKey)
        let result = try await pool.run(script, on: server.config, timeout: 20)
        guard result.succeeded else { throw KeyManagerError.remoteFailed(result.combinedOutput) }
        key.installedOn.removeAll { $0 == server.id }
        try context.save()
    }

    /// Replaces the server's login key: install new -> verify login with it -> switch -> revoke old.
    func rotate(server: Server, to newKey: SSHKeyRecord) async throws -> RotationResult {
        guard server.keyID != newKey.id else { throw KeyManagerError.sameKey }

        // The proof login below pins the host key and cannot ask the user. Make sure a key is known *before*
        // anything is installed, otherwise a failed check would leave an extra key in authorized_keys.
        var hostKeyLine = server.hostKey
        if hostKeyLine == nil {
            _ = try await pool.connection(for: server.config) // trust-on-first-use through the pool's prompter
            hostKeyLine = await pool.learnedHostKey(for: server.id) ?? server.hostKey
        }
        guard let hostKeyLine else { throw SSHError.hostKeyUnverifiable }

        let wasInstalled = newKey.installedOn.contains(server.id)
        try await install(newKey, on: server)

        // Prove the new key really works before abandoning the old one; undo the installation if it does not.
        do {
            let material = try keychain.key(id: newKey.id)
            let probe = try await SSHConnection.connect(
                host: server.host,
                port: server.port,
                username: server.username,
                auth: .key(material),
                pinnedHostKey: hostKeyLine,
                prompter: nil,
                compatibilityMode: server.compatibilityMode
            )
            let check: ExecResult
            do {
                check = try await probe.run("echo vpsmanager-ok", timeout: 15)
            } catch {
                await probe.close()
                throw error
            }
            await probe.close()
            guard check.succeeded, check.stdout.contains("vpsmanager-ok") else {
                throw KeyManagerError.remoteFailed(check.combinedOutput)
            }
        } catch {
            if !wasInstalled { await rollbackInstall(newKey, on: server) }
            throw error
        }

        let oldID = server.keyID
        server.keyID = newKey.id
        try context.save()
        await pool.forget(server.id)

        var result = RotationResult(oldKeyRevoked: false, warning: nil)
        guard let oldID, let old = try context.fetch(FetchDescriptor<SSHKeyRecord>()).first(where: { $0.id == oldID }) else {
            return result
        }
        do {
            let script = try AuthorizedKeys.revokeScript(publicKeyLine: old.publicKey)
            let revoke = try await pool.run(script, on: server.config, timeout: 20)
            if revoke.succeeded {
                old.installedOn.removeAll { $0 == server.id }
                try context.save()
                result.oldKeyRevoked = true
            } else {
                result.warning = "Не удалось удалить старый ключ с сервера: \(revoke.combinedOutput)"
            }
        } catch {
            result.warning = "Не удалось удалить старый ключ с сервера: \(describe(error))"
        }
        return result
    }

    /// Best effort: removes a just-installed key through the still-working old login.
    private func rollbackInstall(_ key: SSHKeyRecord, on server: Server) async {
        guard let script = try? AuthorizedKeys.revokeScript(publicKeyLine: key.publicKey) else { return }
        if let result = try? await pool.run(script, on: server.config, timeout: 20), result.succeeded {
            key.installedOn.removeAll { $0 == server.id }
            try? context.save()
        }
    }

    // MARK: Helpers

    private func sanitized(_ name: String) -> String {
        let allowed = name.unicodeScalars.map { scalar -> Character in
            (scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "-_.".unicodeScalars.contains(scalar)))
                ? Character(scalar) : "-"
        }
        let result = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return result.isEmpty ? "key" : result
    }
}
