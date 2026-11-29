import CryptoKit
import Foundation

/// Public information extracted from an OpenSSH key (type, public blob, fingerprint).
struct OpenSSHPublicInfo: Hashable, Sendable {
    /// e.g. `ssh-ed25519`, `ssh-rsa`, `ecdsa-sha2-nistp256`.
    let type: String
    /// SSH wire-format public key blob.
    let blob: Data

    var base64: String { blob.base64EncodedString() }

    /// Line suitable for `authorized_keys`.
    func authorizedKeysLine(comment: String = "") -> String {
        let trimmed = comment.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "\(type) \(base64)" : "\(type) \(base64) \(trimmed)"
    }

    /// `SHA256:...` (base64 without padding), same as `ssh-keygen -lf`.
    var fingerprint: String {
        OpenSSHPublicInfo.fingerprint(ofBlob: blob)
    }

    static func fingerprint(ofBlob blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        var b64 = Data(digest).base64EncodedString()
        while b64.hasSuffix("=") { b64.removeLast() }
        return "SHA256:" + b64
    }

    /// Parses `ssh-ed25519 AAAA... comment`.
    init(authorizedKeysLine line: String) throws {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else {
            throw OpenSSHKeyError.invalidPublicKey
        }
        self.type = String(parts[0])
        self.blob = blob
    }

    init(type: String, blob: Data) {
        self.type = type
        self.blob = blob
    }
}

enum OpenSSHKeyError: LocalizedError {
    case invalidPublicKey
    case notAnOpenSSHPrivateKey
    case unsupportedFormat(String)
    case unsupportedType(String)
    case passphraseRequired
    case wrongPassphrase

    var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            "Некорректный публичный ключ."
        case .notAnOpenSSHPrivateKey:
            "Файл не похож на приватный ключ в формате OpenSSH (-----BEGIN OPENSSH PRIVATE KEY-----). Старые PEM-ключи можно конвертировать: ssh-keygen -p -f <ключ> -o."
        case .unsupportedFormat(let s):
            "Неподдерживаемый формат ключа: \(s)."
        case .unsupportedType(let t):
            "Тип ключа \(t) не поддерживается. Поддерживаются ed25519, ECDSA (nistp256/384/521, без пароля) и RSA."
        case .passphraseRequired:
            "Ключ защищён паролем — введите passphrase."
        case .wrongPassphrase:
            "Неверный passphrase или повреждённый ключ."
        }
    }
}

/// Minimal reader for the SSH wire format (`uint32` length-prefixed strings).
struct SSHWireReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = Data(data) // re-base indices
        self.offset = 0
    }

    var remaining: Int { data.count - offset }

    mutating func readBytes(_ count: Int) -> Data? {
        guard count >= 0, remaining >= count else { return nil }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    mutating func readUInt32() -> UInt32? {
        guard let b = readBytes(4) else { return nil }
        return b.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    mutating func readString() -> Data? {
        guard let len = readUInt32() else { return nil }
        return readBytes(Int(len))
    }
}

struct SSHWireWriter {
    private(set) var data = Data()

    mutating func writeUInt32(_ value: UInt32) {
        data.append(contentsOf: [
            UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
        ])
    }

    mutating func writeString(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func writeString(_ string: String) {
        writeString(Data(string.utf8))
    }
}

enum OpenSSHKeyParser {
    private static let magic = Data("openssh-key-v1\0".utf8)

    struct ParsedPrivateKey {
        let publicInfo: OpenSSHPublicInfo
        let isEncrypted: Bool
        let comment: String?
    }

    /// Reads the (always unencrypted) public section of an OpenSSH private key.
    static func parsePrivateKey(pem: String) throws -> ParsedPrivateKey {
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let end = "-----END OPENSSH PRIVATE KEY-----"
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(begin), let endRange = trimmed.range(of: end) else {
            throw OpenSSHKeyError.notAnOpenSSHPrivateKey
        }
        let body = trimmed[trimmed.index(trimmed.startIndex, offsetBy: begin.count)..<endRange.lowerBound]
            .filter { !$0.isWhitespace }
        guard let raw = Data(base64Encoded: String(body)), raw.starts(with: magic) else {
            throw OpenSSHKeyError.unsupportedFormat("повреждённые данные")
        }
        var reader = SSHWireReader(raw.dropFirst(magic.count))
        guard
            let cipher = reader.readString(),
            reader.readString() != nil, // kdf name
            reader.readString() != nil, // kdf options
            let count = reader.readUInt32(), count == 1,
            let blob = reader.readString()
        else {
            throw OpenSSHKeyError.unsupportedFormat("неожиданная структура")
        }
        var blobReader = SSHWireReader(blob)
        guard let typeData = blobReader.readString(), let type = String(data: typeData, encoding: .utf8) else {
            throw OpenSSHKeyError.unsupportedFormat("неизвестный тип")
        }
        let isEncrypted = String(data: cipher, encoding: .utf8) != "none"
        return ParsedPrivateKey(
            publicInfo: OpenSSHPublicInfo(type: type, blob: blob),
            isEncrypted: isEncrypted,
            comment: nil
        )
    }

    /// Raw private scalar of an *unencrypted* ECDSA key, padded to the curve size (32/48/66 bytes).
    static func ecdsaPrivateScalar(pem: String) throws -> Data {
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let end = "-----END OPENSSH PRIVATE KEY-----"
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(begin), let endRange = trimmed.range(of: end) else {
            throw OpenSSHKeyError.notAnOpenSSHPrivateKey
        }
        let body = trimmed[trimmed.index(trimmed.startIndex, offsetBy: begin.count)..<endRange.lowerBound]
            .filter { !$0.isWhitespace }
        guard let raw = Data(base64Encoded: String(body)), raw.starts(with: magic) else {
            throw OpenSSHKeyError.unsupportedFormat("повреждённые данные")
        }
        var reader = SSHWireReader(raw.dropFirst(magic.count))
        guard
            let cipher = reader.readString(), String(decoding: cipher, as: UTF8.self) == "none",
            reader.readString() != nil, reader.readString() != nil,
            let count = reader.readUInt32(), count == 1,
            reader.readString() != nil, // public blob
            let section = reader.readString()
        else { throw OpenSSHKeyError.unsupportedFormat("неожиданная структура") }

        var inner = SSHWireReader(section)
        guard
            let check1 = inner.readUInt32(), let check2 = inner.readUInt32(), check1 == check2,
            let typeData = inner.readString(), String(decoding: typeData, as: UTF8.self).hasPrefix("ecdsa-sha2-"),
            let curveData = inner.readString(),
            inner.readString() != nil, // public point
            var scalar = inner.readString()
        else { throw OpenSSHKeyError.unsupportedFormat("секция ECDSA-ключа повреждена") }

        let size: Int
        switch String(decoding: curveData, as: UTF8.self) {
        case "nistp256": size = 32
        case "nistp384": size = 48
        case "nistp521": size = 66
        default: throw OpenSSHKeyError.unsupportedFormat("неизвестная кривая")
        }
        while scalar.count > size, scalar.first == 0 { scalar.removeFirst() } // mpint sign byte
        guard scalar.count <= size else { throw OpenSSHKeyError.unsupportedFormat("секция ECDSA-ключа повреждена") }
        return Data(repeating: 0, count: size - scalar.count) + scalar
    }

    /// Builds the wire-format blob for an ed25519 public key.
    static func ed25519PublicBlob(rawPublicKey: Data) -> Data {
        var w = SSHWireWriter()
        w.writeString("ssh-ed25519")
        w.writeString(rawPublicKey)
        return w.data
    }
}
