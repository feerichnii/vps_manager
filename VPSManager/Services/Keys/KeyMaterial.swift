@preconcurrency import Citadel
import Crypto
import Foundation

/// Private key material as stored in the Keychain: OpenSSH private key text plus optional passphrase.
struct KeyMaterial: Codable, Sendable, Equatable {
    var pem: String
    var passphrase: String?

    var publicInfo: OpenSSHPublicInfo {
        get throws { try OpenSSHKeyParser.parsePrivateKey(pem: pem).publicInfo }
    }

    /// Creates a factory producing fresh `SSHAuthenticationMethod`s (Citadel's methods are single-use).
    /// The key is parsed once, up front, so errors surface here rather than mid-handshake.
    func makeAuthenticationFactory(username: String) throws -> @Sendable () -> SSHAuthenticationMethod {
        let parsed = try OpenSSHKeyParser.parsePrivateKey(pem: pem)
        if parsed.isEncrypted && (passphrase ?? "").isEmpty {
            throw OpenSSHKeyError.passphraseRequired
        }
        let decryptionKey = parsed.isEncrypted ? passphrase.map { Data($0.utf8) } : nil

        switch parsed.publicInfo.type {
        case "ssh-ed25519":
            let key: Curve25519.Signing.PrivateKey
            do {
                key = try Curve25519.Signing.PrivateKey(sshEd25519: pem, decryptionKey: decryptionKey)
            } catch {
                throw parsed.isEncrypted ? OpenSSHKeyError.wrongPassphrase : error
            }
            return { SSHAuthenticationMethod.ed25519(username: username, privateKey: key) }
        case "ssh-rsa":
            let key: Insecure.RSA.PrivateKey
            do {
                key = try Insecure.RSA.PrivateKey(sshRsa: pem, decryptionKey: decryptionKey)
            } catch {
                throw parsed.isEncrypted ? OpenSSHKeyError.wrongPassphrase : error
            }
            return { SSHAuthenticationMethod.rsa(username: username, privateKey: key) }
        default:
            throw OpenSSHKeyError.unsupportedType(parsed.publicInfo.type)
        }
    }

    /// Generates a fresh ed25519 key.
    static func generateEd25519(comment: String) -> KeyMaterial {
        let key = Curve25519.Signing.PrivateKey()
        return KeyMaterial(pem: key.makeSSHRepresentation(comment: comment), passphrase: nil)
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    static func decode(_ data: Data) throws -> KeyMaterial {
        try JSONDecoder().decode(KeyMaterial.self, from: data)
    }
}

extension KeychainStore {
    func setKey(_ material: KeyMaterial, id: UUID) throws {
        try set(try material.encoded(), account: "ssh-key.\(id.uuidString)")
    }

    func key(id: UUID) throws -> KeyMaterial {
        try KeyMaterial.decode(try get(account: "ssh-key.\(id.uuidString)"))
    }

    func deleteKey(id: UUID) throws {
        try delete(account: "ssh-key.\(id.uuidString)")
    }
}
