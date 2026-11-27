import Foundation
import SwiftData

/// Metadata about an SSH key. The private part lives only in the Keychain (account = `id`).
@Model
final class SSHKeyRecord {
    @Attribute(.unique) var id: UUID
    var name: String
    /// OpenSSH key type, e.g. `ssh-ed25519` or `ssh-rsa`.
    var type: String
    /// Public key as an `authorized_keys` line.
    var publicKey: String
    /// `SHA256:...` fingerprint.
    var fingerprint: String
    var createdAt: Date
    /// Servers (`Server.id`) this key has been installed on by the app.
    var installedOn: [UUID]

    init(
        id: UUID = UUID(),
        name: String,
        type: String,
        publicKey: String,
        fingerprint: String,
        createdAt: Date = .now,
        installedOn: [UUID] = []
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.createdAt = createdAt
        self.installedOn = installedOn
    }

    var typeLabel: String {
        switch type {
        case "ssh-ed25519": "ed25519"
        case "ssh-rsa": "RSA"
        default: type
        }
    }
}
