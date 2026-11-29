import Foundation

/// Adds a new server: log in with a password, install the SSH key, prove key login works.
struct ServerProvisioner: Sendable {
    enum Step: Equatable, Sendable {
        case connecting
        case installingKey
        case verifyingKey
    }

    struct Input: Sendable {
        var host: String
        var port: Int
        var username: String
        /// Credentials for the one-time first login (normally the password).
        var initialAuth: SSHAuth
        var keyMaterial: KeyMaterial
        var publicKeyLine: String
        /// Allow legacy SSH algorithms for old servers (see `SSHConnection.connect`).
        var compatibilityMode = false
    }

    struct Output: Sendable {
        /// Host key the user confirmed, `ssh-ed25519 AAAA...`.
        var hostKey: String
        /// `true` if the key was already in `authorized_keys`.
        var keyWasAlreadyInstalled: Bool
    }

    /// Prefix prepended to remote scripts (e.g. `HOME=/tmp/x`). Only used by tests.
    var commandPrefix = ""

    /// Lookup in `~/.ssh/known_hosts` for the first, unpinned connection (nil: always ask the user).
    var knownHosts: KnownHostsLookup?

    func provision(
        _ input: Input,
        prompter: @escaping HostKeyPrompter,
        progress: @escaping @Sendable (Step) -> Void
    ) async throws -> Output {
        progress(.connecting)
        let first = try await SSHConnection.connect(
            host: input.host,
            port: input.port,
            username: input.username,
            auth: input.initialAuth,
            pinnedHostKey: nil,
            prompter: prompter,
            compatibilityMode: input.compatibilityMode,
            knownHosts: knownHosts
        )
        guard let hostKey = first.acceptedHostKey else {
            await first.close()
            throw SSHError.hostKeyUnverifiable
        }

        progress(.installingKey)
        let installed: ExecResult
        do {
            let script = try AuthorizedKeys.installScript(publicKeyLine: input.publicKeyLine)
            installed = try await first.run(commandPrefix + script, timeout: 30)
        } catch {
            await first.close()
            throw error
        }
        await first.close()

        let outcome = installed.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard installed.succeeded, outcome == "INSTALLED" || outcome == "EXISTS" else {
            throw KeyManagerError.remoteFailed(installed.combinedOutput)
        }

        // The decisive check: log in again using only the key, with the host key pinned.
        progress(.verifyingKey)
        let verification = try await SSHConnection.connect(
            host: input.host,
            port: input.port,
            username: input.username,
            auth: .key(input.keyMaterial),
            pinnedHostKey: hostKey,
            prompter: nil,
            compatibilityMode: input.compatibilityMode
        )
        defer { Task { await verification.close() } }
        let check = try await verification.run("echo vpsmanager-ok", timeout: 15)
        guard check.succeeded, check.stdout.contains("vpsmanager-ok") else {
            throw KeyManagerError.remoteFailed(check.combinedOutput)
        }

        return Output(hostKey: hostKey, keyWasAlreadyInstalled: outcome == "EXISTS")
    }
}
