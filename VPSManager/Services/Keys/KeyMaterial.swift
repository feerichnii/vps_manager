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
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            // Decrypting a passphrase-protected ECDSA section would need a separate bcrypt_pbkdf + AES-CTR path.
            if parsed.isEncrypted {
                throw OpenSSHKeyError.unsupportedFormat("ECDSA-ключи с паролем пока не поддерживаются: снимите пароль с копии (ssh-keygen -p -N \"\") или используйте ed25519 либо вход через ssh-agent")
            }
            let scalar = try OpenSSHKeyParser.ecdsaPrivateScalar(pem: pem)
            do {
                switch parsed.publicInfo.type {
                case "ecdsa-sha2-nistp256":
                    let key = try P256.Signing.PrivateKey(rawRepresentation: scalar)
                    return { SSHAuthenticationMethod.p256(username: username, privateKey: key) }
                case "ecdsa-sha2-nistp384":
                    let key = try P384.Signing.PrivateKey(rawRepresentation: scalar)
                    return { SSHAuthenticationMethod.p384(username: username, privateKey: key) }
                default:
                    let key = try P521.Signing.PrivateKey(rawRepresentation: scalar)
                    return { SSHAuthenticationMethod.p521(username: username, privateKey: key) }
                }
            } catch {
                throw OpenSSHKeyError.unsupportedFormat("ключ ECDSA не читается")
            }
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
