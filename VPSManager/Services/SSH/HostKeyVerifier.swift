import Foundation
import NIOCore
import NIOSSH

/// A host key the user has to approve (trust-on-first-use).
struct HostKeyChallenge: Sendable, Equatable {
    let host: String
    let port: Int
    /// `ssh-ed25519 AAAA...`
    let keyLine: String
    let keyType: String
    let fingerprint: String
    /// Shown prominently when `~/.ssh/known_hosts` holds a different key for this address.
    var warning: String? = nil
}

typealias HostKeyPrompter = @Sendable (HostKeyChallenge) async -> Bool

/// Verifies the server's host key.
///
/// * If a key is pinned, the presented key must match exactly (otherwise `hostKeyMismatch`).
/// * If nothing is pinned, `~/.ssh/known_hosts` is consulted (when a lookup is configured): a matching key is
///   accepted silently, a revoked key is refused, a different key is shown to the user with a warning.
/// * Otherwise the `prompter` is asked (TOFU). Without a prompter the connection is refused.
final class HostKeyVerifier: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    /// "No key pinned" and "a key is pinned but cannot be read" must never be confused:
    /// the latter would silently fall back to trust-on-first-use.
    private enum Pin {
        case none
        case key(OpenSSHPublicInfo)
        case corrupted
    }

    private let pin: Pin
    private let prompter: HostKeyPrompter?
    private let knownHosts: KnownHostsLookup?

    /// Set once at app launch (not in tests) so that every connection can reuse the system's trusted host keys.
    nonisolated(unsafe) static var systemKnownHosts: KnownHostsLookup?

    private let lock = NSLock()
    private var _acceptedKeyLine: String?
    private var _failure: SSHError?

    init(
        host: String,
        port: Int,
        pinnedKeyLine: String?,
        prompter: HostKeyPrompter?,
        knownHosts: KnownHostsLookup? = HostKeyVerifier.systemKnownHosts
    ) {
        self.knownHosts = knownHosts
        self.host = host
        self.port = port
        if let pinnedKeyLine, !pinnedKeyLine.trimmingCharacters(in: .whitespaces).isEmpty {
            if let info = try? OpenSSHPublicInfo(authorizedKeysLine: pinnedKeyLine) {
                self.pin = .key(info)
            } else {
                self.pin = .corrupted
            }
        } else {
            self.pin = .none
        }
        self.prompter = prompter
    }

    /// The key that was accepted during the handshake, as an OpenSSH public key line.
    var acceptedKeyLine: String? { lock.withLock { _acceptedKeyLine } }
    /// Why validation failed, if it did (more precise than the generic error NIO reports).
    var failure: SSHError? { lock.withLock { _failure } }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        guard let presented = try? OpenSSHPublicInfo(authorizedKeysLine: line) else {
            fail(.hostKeyRejected, promise: validationCompletePromise)
            return
        }

        switch pin {
        case .corrupted:
            fail(.pinnedHostKeyCorrupted, promise: validationCompletePromise)
            return
        case .key(let pinned):
            if pinned.blob == presented.blob {
                accept(line: line, promise: validationCompletePromise)
            } else {
                fail(.hostKeyMismatch(expected: pinned.fingerprint, actual: presented.fingerprint),
                     promise: validationCompletePromise)
            }
            return
        case .none:
            break
        }

        var warning: String?
        if let match = knownHosts?(host, port) {
            if match.revoked.contains(where: { $0.blob == presented.blob }) {
                fail(.hostKeyRejected, promise: validationCompletePromise)
                return
            }
            if match.keys.contains(where: { $0.blob == presented.blob }) {
                accept(line: line, promise: validationCompletePromise)
                return
            }
            if let other = match.keys.first {
                warning = "В ~/.ssh/known_hosts для этого адреса записан другой ключ (\(other.fingerprint)). Так бывает после переустановки сервера, но может означать и подмену. Доверяйте, только если уверены."
            }
        }

        guard let prompter else {
            fail(.hostKeyUnverifiable, promise: validationCompletePromise)
            return
        }

        let challenge = HostKeyChallenge(
            host: host,
            port: port,
            keyLine: line,
            keyType: presented.type,
            fingerprint: presented.fingerprint,
            warning: warning
        )
        Task { [self] in
            if await prompter(challenge) {
                accept(line: line, promise: validationCompletePromise)
            } else {
                fail(.hostKeyRejected, promise: validationCompletePromise)
            }
        }
    }

    private func accept(line: String, promise: EventLoopPromise<Void>) {
        lock.withLock { _acceptedKeyLine = line }
        promise.succeed(())
    }

    private func fail(_ error: SSHError, promise: EventLoopPromise<Void>) {
        lock.withLock { _failure = error }
        promise.fail(error)
    }
}
