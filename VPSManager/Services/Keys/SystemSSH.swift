import CryptoKit
import Darwin
import Foundation
import Security

// Read-only access to what macOS already has for SSH: keys in `~/.ssh`, the running ssh-agent,
// `known_hosts`, `~/.ssh/config` and passphrases saved by `ssh-add --apple-use-keychain`.
// Nothing in this file writes to or modifies those files.

enum SystemSSH {
    static var sshDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    }

    static func keyTypeLabel(_ type: String?) -> String {
        guard let type else { return "?" }
        switch type {
        case "ssh-ed25519": return "ed25519"
        case "ssh-rsa": return "RSA"
        case "ssh-dss": return "DSA"
        default:
            if type.hasPrefix("ecdsa-") { return "ECDSA" }
            if type.hasPrefix("sk-") { return "FIDO" }
            return type
        }
    }

    /// Types the app can use for login (see `KeyMaterial`).
    static func isSupportedKeyType(_ type: String) -> Bool {
        ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"].contains(type)
    }
}

// MARK: - Keys in ~/.ssh

struct SystemKey: Identifiable, Hashable, Sendable {
    let url: URL
    /// `nil` for legacy PEM files whose public part cannot be read without a passphrase.
    let type: String?
    let fingerprint: String?
    let comment: String?
    let isEncrypted: Bool?
    /// Why the app cannot import this key, if it cannot.
    let unsupportedReason: String?

    var id: String { url.path }
    var fileName: String { url.lastPathComponent }
    var typeLabel: String { SystemSSH.keyTypeLabel(type) }
    var isImportable: Bool { unsupportedReason == nil }
}

enum SystemKeyScanner {
    private static let maxFileSize = 64 * 1024
    private static let skippedNames: Set<String> = ["config", "authorized_keys", "environment", "rc"]

    static func scan(directory: URL = SystemSSH.sshDirectory) -> [SystemKey] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return items
            .filter { url in
                let name = url.lastPathComponent
                guard url.pathExtension != "pub", !name.hasPrefix("known_hosts"), !skippedNames.contains(name) else { return false }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maxFileSize
                else { return false }
                return true
            }
            .compactMap(inspect)
            .sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    /// Returns `nil` for files that are not private keys.
    static func inspect(_ url: URL) -> SystemKey? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let head = text.prefix(60)

        if head.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY") {
            let publicComment = comment(fromPublicKeyNextTo: url)
            guard let parsed = try? OpenSSHKeyParser.parsePrivateKey(pem: text) else {
                return SystemKey(
                    url: url, type: nil, fingerprint: nil, comment: publicComment, isEncrypted: nil,
                    unsupportedReason: "Не удалось прочитать файл ключа."
                )
            }
            let type = parsed.publicInfo.type
            return SystemKey(
                url: url,
                type: type,
                fingerprint: parsed.publicInfo.fingerprint,
                comment: publicComment,
                isEncrypted: parsed.isEncrypted,
                unsupportedReason: type.hasPrefix("ecdsa-") && parsed.isEncrypted
                    ? "ECDSA-ключи с паролем приложение не читает. Используйте вход через ssh-agent или ed25519."
                    : SystemSSH.isSupportedKeyType(type)
                    ? nil
                    : "Тип \(SystemSSH.keyTypeLabel(type)) приложение пока не поддерживает (нужен ed25519, ECDSA или RSA)."
            )
        }

        if head.hasPrefix("-----BEGIN RSA PRIVATE KEY") || head.hasPrefix("-----BEGIN EC PRIVATE KEY")
            || head.hasPrefix("-----BEGIN DSA PRIVATE KEY") || head.hasPrefix("-----BEGIN PRIVATE KEY")
            || head.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY") {
            var type: String?
            var fingerprint: String?
            let publicLine = (try? String(contentsOf: publicKeyURL(for: url), encoding: .utf8))
                .flatMap { try? OpenSSHPublicInfo(authorizedKeysLine: $0) }
            if let publicLine {
                type = publicLine.type
                fingerprint = publicLine.fingerprint
            }
            return SystemKey(
                url: url, type: type, fingerprint: fingerprint,
                comment: comment(fromPublicKeyNextTo: url),
                isEncrypted: head.contains("ENCRYPTED") || text.contains("Proc-Type: 4,ENCRYPTED"),
                unsupportedReason: "Старый PEM-формат. Конвертируйте копию: ssh-keygen -p -f <ключ> -o."
            )
        }
        return nil
    }

    private static func publicKeyURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".pub")
    }

    private static func comment(fromPublicKeyNextTo url: URL) -> String? {
        guard let line = try? String(contentsOf: publicKeyURL(for: url), encoding: .utf8) else { return nil }
        let parts = line.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst(2).joined(separator: " ")
    }
}

// MARK: - ssh-agent

struct AgentIdentity: Identifiable, Hashable, Sendable {
    let info: OpenSSHPublicInfo
    let comment: String

    var id: String { fingerprint }
    var fingerprint: String { info.fingerprint }
    var typeLabel: String { SystemSSH.keyTypeLabel(info.type) }
}

enum SSHAgentError: LocalizedError {
    case noSocket
    case connectFailed(String)
    case protocolError(String)
    case refused

    var errorDescription: String? {
        switch self {
        case .refused:
            "ssh-agent отказался подписывать (ключ не загружен или подтверждение отклонено)."
        case .noSocket:
            "ssh-agent не найден: переменная SSH_AUTH_SOCK не задана."
        case .connectFailed(let reason):
            "Не удалось подключиться к ssh-agent: \(reason)"
        case .protocolError(let reason):
            "Неожиданный ответ ssh-agent: \(reason)"
        }
    }
}

/// Minimal ssh-agent client: `SSH_AGENTC_REQUEST_IDENTITIES` (listing, read-only) and `SSH_AGENTC_SIGN_REQUEST`
/// (used only for logging in to a server the user switched to agent mode).
enum SSHAgentClient {
    private static let requestIdentities: UInt8 = 11
    private static let signRequest: UInt8 = 13
    private static let signResponse: UInt8 = 14
    private static let identitiesAnswer: UInt8 = 12
    private static let maxResponse = 1 << 20

    /// `SSH_AUTH_SOCK` of this process, or of the user's launchd session (what Terminal gets).
    static func defaultSocketPath() -> String? {
        if let path = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !path.isEmpty { return path }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["getenv", "SSH_AUTH_SOCK"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (output?.isEmpty ?? true) ? nil : output
    }

    static func listIdentities(socketPath: String? = nil, timeout: TimeInterval = 3) throws -> [AgentIdentity] {
        guard let path = socketPath ?? defaultSocketPath() else { throw SSHAgentError.noSocket }
        let fd = try connect(path: path, timeout: timeout)
        defer { close(fd) }

        try writeAll(fd, Data([0, 0, 0, 1, requestIdentities]))
        let header = try readExactly(fd, 4)
        let length = Int(header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard length >= 1, length <= maxResponse else { throw SSHAgentError.protocolError("длина ответа \(length)") }
        let payload = try readExactly(fd, length)

        guard payload.first == identitiesAnswer else {
            throw SSHAgentError.protocolError("тип сообщения \(payload.first.map(String.init) ?? "?")")
        }
        var reader = SSHWireReader(payload.dropFirst())
        guard let count = reader.readUInt32(), count <= 1024 else { throw SSHAgentError.protocolError("число ключей") }
        var identities: [AgentIdentity] = []
        for _ in 0..<count {
            guard let blob = reader.readString(), let commentData = reader.readString() else {
                throw SSHAgentError.protocolError("обрыв списка ключей")
            }
            var blobReader = SSHWireReader(blob)
            guard let typeData = blobReader.readString(), let type = String(data: typeData, encoding: .utf8) else { continue }
            identities.append(AgentIdentity(
                info: OpenSSHPublicInfo(type: type, blob: blob),
                comment: String(decoding: commentData, as: UTF8.self)
            ))
        }
        return identities
    }

    /// Asks the agent to sign `data` with the key identified by `blob`. Blocks until the agent answers or `timeout`
    /// passes (an agent may wait for a Touch ID confirmation).
    static func sign(blob: Data, data: Data, socketPath: String, timeout: TimeInterval = 30) throws -> (algorithm: String, signature: Data) {
        let fd = try connect(path: socketPath, timeout: timeout)
        defer { close(fd) }

        var body = SSHWireWriter()
        body.writeString(blob)
        body.writeString(data)
        body.writeUInt32(0) // flags: plain signature for ed25519 and ECDSA
        var message = SSHWireWriter()
        message.writeUInt32(UInt32(body.data.count + 1))
        var packet = message.data
        packet.append(signRequest)
        packet.append(body.data)
        try writeAll(fd, packet)

        let header = try readExactly(fd, 4)
        let length = Int(header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard length >= 1, length <= maxResponse else { throw SSHAgentError.protocolError("длина ответа \(length)") }
        let payload = try readExactly(fd, length)
        guard payload.first == signResponse else {
            throw SSHAgentError.refused
        }
        var reader = SSHWireReader(payload.dropFirst())
        guard let signatureBlob = reader.readString() else { throw SSHAgentError.protocolError("пустая подпись") }
        var blobReader = SSHWireReader(signatureBlob)
        guard let algorithm = blobReader.readString(), let signature = blobReader.readString() else {
            throw SSHAgentError.protocolError("формат подписи")
        }
        return (String(decoding: algorithm, as: UTF8.self), signature)
    }

    // MARK: Socket helpers

    private static func connect(path: String, timeout: TimeInterval) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw SSHAgentError.connectFailed("слишком длинный путь к сокету") }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHAgentError.connectFailed(String(cString: strerror(errno))) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { dest in
                _ = path.withCString { strncpy(dest, $0, capacity - 1) }
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw SSHAgentError.connectFailed(reason)
        }
        return fd
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { buffer in
            while sent < data.count {
                let n = write(fd, buffer.baseAddress! + sent, data.count - sent)
                if n <= 0 { throw SSHAgentError.connectFailed(String(cString: strerror(errno))) }
                sent += n
            }
        }
    }

    private static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        var received = 0
        try data.withUnsafeMutableBytes { buffer in
            while received < count {
                let n = read(fd, buffer.baseAddress! + received, count - received)
                if n == 0 { throw SSHAgentError.protocolError("агент закрыл соединение") }
                if n < 0 { throw SSHAgentError.connectFailed(String(cString: strerror(errno))) }
                received += n
            }
        }
        return data
    }
}

// MARK: - known_hosts

struct KnownHostEntry: Identifiable, Hashable, Sendable {
    enum Marker: Sendable { case none, revoked }

    let id: Int
    /// Raw first field: `host`, `[host]:port`, `a,b`, or `|1|salt|hash`.
    let hostField: String
    let marker: Marker
    let key: OpenSSHPublicInfo

    var isHashed: Bool { hostField.hasPrefix("|1|") }
    var displayHost: String { isHashed ? "хост скрыт (хеш)" : hostField.replacingOccurrences(of: ",", with: ", ") }
}

struct KnownHostsMatch: Sendable, Equatable {
    var keys: [OpenSSHPublicInfo] = []
    var revoked: [OpenSSHPublicInfo] = []
}

typealias KnownHostsLookup = @Sendable (String, Int) -> KnownHostsMatch?

struct KnownHostsFile: Sendable {
    let entries: [KnownHostEntry]

    static var defaultURL: URL { SystemSSH.sshDirectory.appendingPathComponent("known_hosts") }

    init(contents: String) {
        var result: [KnownHostEntry] = []
        for (index, rawLine) in contents.split(whereSeparator: \.isNewline).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            var fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            var marker = KnownHostEntry.Marker.none
            if fields.first?.hasPrefix("@") == true {
                let name = fields.removeFirst()
                guard name == "@revoked" else { continue } // @cert-authority lines are not host keys
                marker = .revoked
            }
            guard fields.count >= 3,
                  let key = try? OpenSSHPublicInfo(authorizedKeysLine: "\(fields[1]) \(fields[2])")
            else { continue }
            result.append(KnownHostEntry(id: index, hostField: fields[0], marker: marker, key: key))
        }
        entries = result
    }

    static func load(from url: URL = defaultURL) -> KnownHostsFile {
        KnownHostsFile(contents: (try? String(contentsOf: url, encoding: .utf8)) ?? "")
    }

    /// Keys recorded for `host:port`, using OpenSSH's matching rules (hashed names, `[host]:port`, wildcards, negation).
    func match(host: String, port: Int) -> KnownHostsMatch {
        let name = host.lowercased()
        let candidate = port == 22 ? name : "[\(name)]:\(port)"
        var result = KnownHostsMatch()
        for entry in entries where Self.matches(hostField: entry.hostField, candidate: candidate) {
            if entry.marker == .revoked {
                result.revoked.append(entry.key)
            } else {
                result.keys.append(entry.key)
            }
        }
        return result
    }

    private static func matches(hostField: String, candidate: String) -> Bool {
        if hostField.hasPrefix("|1|") {
            let parts = hostField.split(separator: "|", omittingEmptySubsequences: false)
            // "", "1", salt, hash
            guard parts.count == 4, let salt = Data(base64Encoded: String(parts[2])),
                  let expected = Data(base64Encoded: String(parts[3])) else { return false }
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(candidate.utf8), using: SymmetricKey(data: salt))
            return Data(mac) == expected
        }
        var positive = false
        for pattern in hostField.split(separator: ",").map({ String($0).lowercased() }) {
            if pattern.hasPrefix("!") {
                if wildcardMatch(String(pattern.dropFirst()), candidate) { return false }
            } else if wildcardMatch(pattern, candidate) {
                positive = true
            }
        }
        return positive
    }

    /// `*` and `?` wildcards.
    static func wildcardMatch(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern.unicodeScalars), t = Array(text.unicodeScalars)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

/// Lets the host key check accept servers already trusted in `~/.ssh/known_hosts`.
enum SystemKnownHosts {
    static let defaultsKey = "trustSystemKnownHosts"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func lookup(host: String, port: Int) -> KnownHostsMatch? {
        guard isEnabled else { return nil }
        return KnownHostsFile.load().match(host: host, port: port)
    }
}

// MARK: - ~/.ssh/config

struct SSHConfigHost: Identifiable, Hashable, Sendable {
    let alias: String
    var hostName: String?
    var port: Int?
    var user: String?
    var identityFiles: [String] = []

    var id: String { alias }
    var address: String { hostName ?? alias }
}

enum SSHConfigParser {
    static var defaultURL: URL { SystemSSH.sshDirectory.appendingPathComponent("config") }

    static func load(from url: URL = defaultURL) -> [SSHConfigHost] {
        parse((try? String(contentsOf: url, encoding: .utf8)) ?? "")
    }

    /// Concrete `Host` entries (no wildcards). Options from `Host *` and the file header fill in missing values.
    /// `Match` blocks and `Include` are ignored.
    static func parse(_ text: String) -> [SSHConfigHost] {
        struct Block {
            var patterns: [String]
            var hostName: String?
            var port: Int?
            var user: String?
            var identityFiles: [String] = []
        }

        var blocks: [Block] = [Block(patterns: ["*"])] // header options apply to everything
        var current: Int? = 0

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let (key, value) = splitOption(line) else { continue }

            switch key.lowercased() {
            case "host":
                blocks.append(Block(patterns: tokens(value)))
                current = blocks.count - 1
            case "match":
                current = nil
            case "hostname":
                if let i = current, blocks[i].hostName == nil { blocks[i].hostName = unquote(value) }
            case "port":
                if let i = current, blocks[i].port == nil { blocks[i].port = Int(unquote(value)) }
            case "user":
                if let i = current, blocks[i].user == nil { blocks[i].user = unquote(value) }
            case "identityfile":
                if let i = current { blocks[i].identityFiles.append(unquote(value)) }
            default:
                break
            }
        }

        let defaults = blocks.filter { $0.patterns == ["*"] }
        var hosts: [SSHConfigHost] = []
        var seen = Set<String>()
        for block in blocks {
            for alias in block.patterns where !alias.contains(where: { "*?!".contains($0) }) {
                guard seen.insert(alias).inserted else { continue }
                var host = SSHConfigHost(
                    alias: alias, hostName: block.hostName, port: block.port, user: block.user,
                    identityFiles: block.identityFiles
                )
                for fallback in defaults {
                    host.port = host.port ?? fallback.port
                    host.user = host.user ?? fallback.user
                    if host.identityFiles.isEmpty { host.identityFiles = fallback.identityFiles }
                }
                hosts.append(host)
            }
        }
        return hosts
    }

    static func expand(identityFile path: String) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == "~" { return URL(fileURLWithPath: home) }
        if path.hasPrefix("~/") { return URL(fileURLWithPath: home + "/" + path.dropFirst(2)) }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return SystemSSH.sshDirectory.appendingPathComponent(path)
    }

    private static func splitOption(_ line: String) -> (String, String)? {
        guard let index = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else { return nil }
        let key = String(line[..<index])
        var value = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("=") { value = String(value.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return value.isEmpty ? nil : (key, value)
    }

    private static func tokens(_ value: String) -> [String] {
        value.split(whereSeparator: \.isWhitespace).map { unquote(String($0)) }
    }

    private static func unquote(_ value: String) -> String {
        var v = value.trimmingCharacters(in: .whitespaces)
        if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
        return v
    }
}

// MARK: - Passphrases saved by `ssh-add --apple-use-keychain`

enum SSHKeychainPassphrase {
    /// macOS `ssh-add --apple-use-keychain` stores the passphrase as a generic password:
    /// service "OpenSSH", account = absolute path of the key file. Reading it may show a system permission prompt.
    static func lookup(forKeyAt url: URL) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "OpenSSH",
            kSecAttrAccount as String: url.path,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
