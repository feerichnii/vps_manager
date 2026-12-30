import Foundation

enum RulesdError: LocalizedError, Equatable {
    /// rulesd answered with `{"error": …}`.
    case server(code: String, message: String, detail: String?)
    /// No JSON at all: sudo asked for a password, the binary is missing, the shell failed…
    case transport(String)
    /// The server speaks a different contract version than this build of the app.
    case apiMismatch(server: Int, app: Int)
    case notInstalled

    /// Error codes of the contract (`server/internal/apperr`). Unknown codes stay readable through `code`.
    enum Kind: String, Sendable, CaseIterable {
        case notInstalled = "not_installed"
        case apiMismatch = "api_mismatch"
        case validation
        case revisionConflict = "revision_conflict"
        case mihomoCheckFailed = "mihomo_check_failed"
        case reloadFailedRolledBack = "reload_failed_rolled_back"
        case reloadFailedDown = "reload_failed_down"
        case linkUnreachable = "link_unreachable"
        case permission
        case `internal`
        /// Another operation holds the node lock; nothing changed, retrying is safe.
        case busy
        /// The deadline passed: the outcome is unknown, not failed.
        case timeout
        /// Automatic rollback failed; a person has to look (docs/RECOVERY.md).
        case recoveryRequired = "recovery_required"
        /// The operation was cut off (kill, reboot) and closed later; the previous state is back.
        case interrupted
        /// The operation ID is already taken by an operation of another kind or with other parameters.
        case operationConflict = "operation_conflict"
        /// The server has no operation with this ID: it never started or was pruned long ago.
        case operationNotFound = "operation_not_found"
    }

    var kind: Kind? { code.flatMap(Kind.init(rawValue:)) }

    var errorDescription: String? {
        switch self {
        case .server(_, let message, let detail):
            var text = message
            if let detail, !detail.isEmpty { text += ": \(detail)" }
            switch kind {
            case .busy: text += ". Узел занят другой операцией, ничего не изменено — повторите позже."
            case .timeout: text += ". Результат неизвестен: проверьте состояние узла, прежде чем повторять."
            case .recoveryRequired: text += ". Нужно ручное восстановление (docs/RECOVERY.md)."
            default: break
            }
            return text
        case .transport(let output):
            if output.contains("a password is required") || output.contains("password is required") {
                return "Нужен root или sudo без пароля (sudo -n). Вывод: \(output)"
            }
            return "rulesd не ответил JSON: \(output.isEmpty ? "пустой вывод" : output)"
        case .apiMismatch(let server, let app):
            return server > app
                ? "Серверная часть новее приложения (api \(server), приложение знает \(app)). Обновите VPS Manager."
                : "Серверная часть устарела (api \(server), нужен \(app)). Обновите узел из раздела «Цепочка»."
        case .notInstalled:
            return "rulesd на сервере не установлен"
        }
    }

    var code: String? {
        if case .server(let code, _, _) = self { return code }
        return nil
    }
}

/// Typed calls to `rulesd … --json` over SSH. Every call runs as root (directly or through `sudo -n`).
/// Inputs that may be large or secret (rules, keys, PROXY_URL) go through a file uploaded by SFTP into a private
/// staging directory, never through the command line: `/proc/<pid>/cmdline` is world-readable on Linux.
struct RulesdClient: Sendable {
    static let supportedAPI = 1
    static let installedBinary = "/usr/local/bin/rulesd"

    /// Server worst case for apply/rollback is about 165 s (server/internal/cli/cli.go: lock 15 + recovery of an
    /// interrupted operation 40 + mihomo -t 30 + restart 30 + readiness 10 + rollback 40). The client waits longer,
    /// so a slow but finished operation is not "unknown".
    static let applyTimeout: TimeInterval = 200
    /// install = preflight, units, release switch and the same apply budget, plus `enable --now`.
    static let installTimeout: TimeInterval = 300
    /// Plain mutations wait for the node lock (15 s) and recovery of an interrupted apply (40 s) before quick file work.
    static let mutationTimeout: TimeInterval = 90
    /// link add also probes the new link over SSH.
    static let linkAddTimeout: TimeInterval = mutationTimeout + 40
    /// After a lost answer the client asks `operation ID` this long, with pauses 1, 2, 4, 8, 8… s. It never resends the mutation.
    static let operationPollBudget: TimeInterval = 90
    static let operationFeature = "operation_id"

    let pool: SSHConnectionPool
    /// Where the ID of every tracked mutation is written before it is sent.
    var intents: OperationIntentStore = .standard
    var uploader: RemoteUploader { RemoteUploader(pool: pool) }

    // MARK: - Calls

    /// nil when rulesd is not installed on the server.
    func version(on server: ServerConfig) async throws -> RulesdVersion? {
        let probe = try await pool.run("command -v \(Self.installedBinary) >/dev/null 2>&1 && echo yes || echo no", on: server, timeout: 20)
        guard probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "yes" else { return nil }
        // `version` needs no root.
        let result = try await pool.run("\(Self.installedBinary) version --json", on: server, timeout: 20)
        return try Self.decode(RulesdVersion.self, from: result)
    }

    /// Fails with `apiMismatch` / `notInstalled` unless the installed rulesd speaks our contract.
    func requireCompatible(on server: ServerConfig) async throws -> RulesdVersion {
        guard let version = try await version(on: server), version.installed else { throw RulesdError.notInstalled }
        guard version.api == Self.supportedAPI else {
            throw RulesdError.apiMismatch(server: version.api, app: Self.supportedAPI)
        }
        return version
    }

    func rules(on server: ServerConfig) async throws -> RulesSet {
        try await call(["rules", "show"], on: server)
    }

    /// Replaces the whole rule set if the server still has `revision`; otherwise throws `revision_conflict`.
    func replaceRules(_ replacement: RulesReplacement, ifRevision revision: String, on server: ServerConfig) async throws -> RevisionChange {
        let data = try JSONEncoder().encode(replacement)
        return try await withStagedFile(data, named: "rules.json", on: server) { path in
            try await call(
                ["rules", "replace", "--file", path, "--if-revision", revision],
                on: server, timeout: Self.mutationTimeout, mutating: true
            )
        }
    }

    func node(on server: ServerConfig) async throws -> NodeDescription {
        try await call(["node", "show"], on: server)
    }

    func route(_ target: String, on server: ServerConfig) async throws -> RouteResult {
        try await call(["route", target], on: server)
    }

    func diff(on server: ServerConfig) async throws -> RulesDiff {
        try await call(["diff"], on: server)
    }

    func apply(
        on server: ServerConfig,
        prepareOperation: (@Sendable (_ operationID: String) async throws -> Void)? = nil
    ) async throws -> ApplyResult {
        try await tracked(["apply"], on: server, prepareOperation: prepareOperation)
    }

    func history(on server: ServerConfig) async throws -> HistoryList {
        try await call(["history"], on: server)
    }

    func rollback(
        to id: String,
        on server: ServerConfig,
        prepareOperation: (@Sendable (_ operationID: String) async throws -> Void)? = nil
    ) async throws -> ApplyResult {
        try await tracked(["rollback", id], on: server, prepareOperation: prepareOperation)
    }

    /// Status of an operation started with an ID. Read-only: safe to ask while the operation is still running.
    func operation(_ id: String, on server: ServerConfig, timeout: TimeInterval = 30) async throws -> OperationStatusResponse {
        try await call(["operation", id], on: server, timeout: timeout)
    }

    /// apply/rollback with a client ID when the server supports it. A lost answer is resolved by asking the status
    /// with bounded backoff, never by sending the mutation again. An older server gets the plain call.
    private func tracked(
        _ arguments: [String],
        on server: ServerConfig,
        prepareOperation: (@Sendable (_ operationID: String) async throws -> Void)? = nil
    ) async throws -> ApplyResult {
        // Capability discovery must answer. "Unknown" (transport error, no JSON) is not "old server": an untracked
        // mutation on a server that would have given us an ID is exactly the case the ID exists for.
        guard let version = try await version(on: server) else { throw RulesdError.notInstalled }
        guard version.supports(Self.operationFeature) else {
            return try await call(arguments, on: server, timeout: Self.applyTimeout, mutating: true)
        }
        let id = Self.newOperationID()
        // Durable intent first, in the client's own store and in the caller's journal if it keeps one.
        try intents.record(OperationIntent(
            id: id, serverID: server.id, serverName: server.name, host: server.host, port: server.port,
            kind: arguments[0], params: arguments.count > 1 ? "history=" + arguments[1] : "", startedAt: .now
        ))
        do {
            try await prepareOperation?(id)
        } catch {
            intents.finish(id) // nothing was sent
            throw error
        }
        do {
            let result: ApplyResult = try await call(arguments + ["--operation-id", id], on: server, timeout: Self.applyTimeout, mutating: true)
            intents.finish(id)
            return result
        } catch let error as RulesdError {
            switch error {
            case .server(let code, _, _) where code != RulesdError.Kind.timeout.rawValue:
                // A real answer from rulesd: the outcome is known.
                intents.finish(id)
                throw error
            default:
                // Deadline, broken session, no JSON: the mutation may have run. Ask, never resend.
                return try await resolve(id, on: server, cause: error)
            }
        } catch is CancellationError {
            // The intent stays on disk for the next launch.
            throw CancellationError()
        } catch {
            return try await resolve(id, on: server, cause: RulesdError.transport(describe(error)))
        }
    }

    /// Asks the server about an intent left from an earlier session. nil — still unknown (keep asking later).
    func resolvePending(_ intent: OperationIntent, on server: ServerConfig) async -> String? {
        // The same UUID may point at another machine by now.
        guard intent.host == server.host, intent.port == server.port else { return nil }
        let status: OperationStatusResponse
        do {
            status = try await operation(intent.id, on: server, timeout: 30)
        } catch let error as RulesdError where error.kind == .operationNotFound
            && Date().timeIntervalSince(intent.startedAt) > Self.applyTimeout + Self.operationPollBudget {
            intents.finish(intent.id)
            return "\(intent.kind) \(intent.id): сервер её не знает (не начиналась или уже удалена из журнала)"
        } catch {
            return nil
        }
        switch status.operation.outcome {
        case .committed where status.operation.finished:
            intents.finish(intent.id)
            return "\(intent.kind) \(intent.id): выполнена"
        case .rolledBack where status.operation.finished:
            intents.finish(intent.id)
            return "\(intent.kind) \(intent.id): откатилась (\(status.operation.error?.message ?? "без подробностей"))"
        case .recoveryRequired:
            intents.finish(intent.id)
            return "\(intent.kind) \(intent.id): нужно ручное восстановление (docs/RECOVERY.md)"
        default:
            if status.operation.finished {
                intents.finish(intent.id)
                return "\(intent.kind) \(intent.id): закрыта на сервере (\(status.operation.phase))"
            }
            return nil
        }
    }

    /// Polls the status until the operation finishes or the budget runs out. Anything short of a definite
    /// committed / rolled back / recovery required stays the original "unknown" error.
    private func resolve(_ id: String, on server: ServerConfig, cause: RulesdError) async throws -> ApplyResult {
        // Monotonic budget: wall-clock jumps (sleep, NTP) must not stretch or cut the wait. Each status call gets
        // at most what is left of the budget.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(Self.operationPollBudget))
        var pause: Int64 = 1
        var seen: OperationStatus?
        while clock.now < deadline {
            let remainingBeforeSleep = deadline - clock.now
            try await Task.sleep(for: min(.seconds(pause), remainingBeforeSleep))
            pause = min(pause * 2, 8)
            let remaining = (deadline - clock.now) / .seconds(1)
            guard remaining > 1 else { break }
            guard let status = try? await operation(id, on: server, timeout: min(30, remaining)) else { continue }
            seen = status.operation
            switch status.operation.outcome {
            case .committed:
                guard status.operation.finished else { continue }
                if let result = status.operation.result {
                    intents.finish(id)
                    return result
                }
            case .rolledBack:
                guard status.operation.finished else { continue }
                let failure = status.operation.error
                intents.finish(id)
                throw RulesdError.server(
                    code: failure?.code ?? RulesdError.Kind.interrupted.rawValue,
                    message: failure?.message ?? "Операция откатилась",
                    detail: "операция \(id)"
                )
            case .recoveryRequired:
                intents.finish(id)
                throw RulesdError.server(
                    code: RulesdError.Kind.recoveryRequired.rawValue,
                    message: status.operation.error?.message ?? "Автоматический откат не удался",
                    detail: "операция \(id)"
                )
            case .unknown:
                if status.operation.finished { break }
                continue
            }
            break
        }
        let phase = seen.map { "фаза \($0.phase)" } ?? "сервер не знает операцию \(id)"
        throw RulesdError.server(code: RulesdError.Kind.timeout.rawValue, message: "Результат операции неизвестен (\(phase))", detail: cause.errorDescription)
    }

    /// Same shape as the server's IDs: op-<UTC time>-<12 hex>.
    static func newOperationID(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        let hex = (0..<6).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        return "op-\(formatter.string(from: now))-\(hex)"
    }

    func status(on server: ServerConfig) async throws -> NodeStatus {
        try await call(["status"], on: server, timeout: 30)
    }

    func doctor(on server: ServerConfig) async throws -> DoctorReport {
        try await call(["doctor"], on: server)
    }

    /// `binary` is the staged rulesd on a fresh server, the installed one on updates.
    /// `rulesdSHA256` / `mihomoSHA256` are checked on the server before either binary is executed. nil — older call.
    func install(
        role: ChainRole, releaseDirectory: String, binary: String,
        rulesdSHA256: String? = nil, mihomoSHA256: String? = nil,
        on server: ServerConfig
    ) async throws -> InstallResult {
        var args = ["install", "--role", role.rawValue, "--release-dir", releaseDirectory]
        if let rulesdSHA256, let mihomoSHA256 {
            args += ["--rulesd-sha256", rulesdSHA256, "--mihomo-sha256", mihomoSHA256]
        }
        return try await call(args, binary: binary, on: server, timeout: Self.installTimeout, mutating: true)
    }

    func uninstall(purge: Bool, on server: ServerConfig, binary: String = installedBinary) async throws -> UninstallResult {
        try await call(["uninstall"] + (purge ? ["--purge"] : []), binary: binary, on: server, timeout: 120, mutating: true)
    }

    /// Uninstall deletes `/usr/local/bin/rulesd`. A second call must not fail just because that path is gone.
    /// `stagedRulesd` is the bundled binary for this server: it finishes leftovers when the installed copy is already gone.
    func uninstallIfPresent(
        purge: Bool,
        on server: ServerConfig,
        stagedRulesd: @Sendable () async throws -> Data
    ) async throws -> UninstallResult {
        if try await version(on: server) != nil {
            do {
                return try await uninstall(purge: purge, on: server)
            } catch let error as RulesdError {
                // The binary can disappear between the version probe and the uninstall, including after a first
                // uninstall that already removed it and then lost the answer.
                guard case .transport(let output) = error, output.contains("No such file or directory") else { throw error }
            }
        }
        guard try await hasUninstallLeftovers(purge: purge, on: server) else {
            return UninstallResult(purged: purge, changed: false, steps: [])
        }
        let data = try await stagedRulesd()
        return try await uninstall(purge: purge, stagedRulesd: data, on: server)
    }

    /// True when uninstall still has something to remove even though `/usr/local/bin/rulesd` is gone.
    func hasUninstallLeftovers(purge: Bool, on server: ServerConfig) async throws -> Bool {
        let result = try await pool.run(Self.leftoverProbe(purge: purge), on: server, timeout: 20)
        let answer = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, answer == "dirty" || answer == "clean" else {
            throw RulesdError.transport(result.combinedOutput.isEmpty ? "не удалось проверить остатки серверной части" : result.combinedOutput)
        }
        return answer == "dirty"
    }

    /// Paths `rulesd uninstall` removes. A missing binary is not enough to call the node clean.
    static func leftoverProbe(purge: Bool) -> String {
        var checks = [
            "[ -e /usr/local/bin/rulesd ]",
            "[ -e /usr/local/lib/selfvpn ]",
            "[ -e /etc/systemd/system/selfvpn-mihomo.service ]",
            "[ -e /etc/systemd/system/selfvpn-link@.service ]",
        ]
        if purge {
            checks += [
                "[ -e /etc/selfvpn ]",
                "[ -e /var/lib/selfvpn ]",
                "id -u selfvpn >/dev/null 2>&1",
                "id -u selfvpn-link >/dev/null 2>&1",
            ]
        }
        let body = checks.joined(separator: " || ")
        return ServiceCommands.asRoot("if \(body); then echo dirty; else echo clean; fi")
    }

    private func uninstall(purge: Bool, stagedRulesd data: Data, on server: ServerConfig) async throws -> UninstallResult {
        let uploader = uploader
        let staging = try await uploader.makeStagingDirectory(on: server)
        do {
            let path = try staging.file("rulesd")
            try await uploader.upload(data, to: path, mode: "0755", on: server)
            let result = try await uninstall(purge: purge, on: server, binary: path)
            try await uploader.cleanup(staging, on: server)
            return result
        } catch {
            try? await uploader.cleanup(staging, on: server)
            throw error
        }
    }

    func linkKeygen(on ingress: ServerConfig) async throws -> LinkKey {
        try await call(["link", "keygen"], on: ingress, timeout: Self.mutationTimeout, mutating: true)
    }

    func linkAuthorize(name: String, publicKey: String, on egress: ServerConfig) async throws -> LinkAuthorization {
        try await withStagedFile(Data((publicKey + "\n").utf8), named: "link.pub", on: egress) { path in
            try await call(
                ["link", "authorize", "--name", name, "--public-key-file", path],
                on: egress, timeout: Self.mutationTimeout, mutating: true
            )
        }
    }

    func linkRevoke(name: String, on egress: ServerConfig) async throws -> LinkRevoked {
        try await call(["link", "revoke", "--name", name], on: egress, timeout: Self.mutationTimeout, mutating: true)
    }

    /// Creates `selfvpn-link@<name>` on the ingress. `group`: add the outbound to this fallback group.
    func linkAdd(
        name: String,
        egress: ServerConfig,
        hostKey: String,
        group: String?,
        on ingress: ServerConfig
    ) async throws -> LinkAdded {
        try await withStagedFile(Data((hostKey + "\n").utf8), named: "egress-host.pub", on: ingress) { path in
            var args = ["link", "add", "--name", name, "--host", egress.host, "--port", String(egress.port), "--host-key-file", path]
            if let group { args += ["--group", group] }
            return try await call(args, on: ingress, timeout: Self.linkAddTimeout, mutating: true)
        }
    }

    /// Puts `members` first in the fallback group, in this order. `linkAdd` only appends, so it cannot reorder.
    func linkOrder(group: String, members: [String], on ingress: ServerConfig) async throws -> LinkOrdered {
        try await call(
            ["link", "order", "--group", group, "--members", members.joined(separator: ",")],
            on: ingress, timeout: Self.mutationTimeout, mutating: true
        )
    }

    func linkRemove(name: String, on ingress: ServerConfig) async throws -> LinkRemoved {
        try await call(["link", "remove", "--name", name], on: ingress, timeout: Self.mutationTimeout, mutating: true)
    }

    func secretStatus(on server: ServerConfig) async throws -> SecretStatus {
        try await call(["secret", "status"], on: server)
    }

    /// The value travels by SFTP into a 0700 directory; rulesd deletes the file right after reading it.
    func setSecret(name: String, value: String, on server: ServerConfig) async throws -> SecretSetResult {
        try await withStagedFile(Data(value.utf8), named: "secret", on: server) { path in
            try await call(
                ["secret", "set", "--name", name, "--file", path],
                on: server, timeout: Self.mutationTimeout, mutating: true
            )
        }
    }

    func unsetSecret(name: String, on server: ServerConfig) async throws -> SecretSetResult {
        try await call(["secret", "unset", "--name", name], on: server, timeout: Self.mutationTimeout, mutating: true)
    }

    // MARK: - Plumbing

    func call<T: Decodable>(
        _ arguments: [String],
        binary: String = RulesdClient.installedBinary,
        on server: ServerConfig,
        timeout: TimeInterval = 45,
        mutating: Bool = false
    ) async throws -> T {
        let command = Self.command(arguments, binary: binary)
        let result: ExecResult
        do {
            result = try await pool.run(command, on: server, timeout: timeout, idempotent: !mutating)
        } catch {
            throw mutating ? Self.unknownOutcome(error) : error
        }
        return try Self.decode(T.self, from: result)
    }

    /// A mutation whose answer never arrived (deadline, broken session) may have finished on the server. It becomes
    /// `timeout` — "check the node before repeating" — and is never retried blindly.
    static func unknownOutcome(_ error: Error) -> Error {
        switch error as? SSHError {
        case .timeout, .interrupted:
            RulesdError.server(code: RulesdError.Kind.timeout.rawValue, message: "Ответ rulesd не получен", detail: describe(error))
        default:
            error
        }
    }

    /// `rulesd <args> --json`, every argument quoted, run as root.
    static func command(_ arguments: [String], binary: String = installedBinary) -> String {
        let line = ([binary] + arguments + ["--json"]).map(shellQuote).joined(separator: " ")
        return ServiceCommands.asRoot(line)
    }

    static func decode<T: Decodable>(_ type: T.Type, from result: ExecResult) throws -> T {
        let data = Data(result.stdout.utf8)
        if result.succeeded, let value = try? JSONDecoder().decode(T.self, from: data) {
            return value
        }
        if let body = try? JSONDecoder().decode(RulesdErrorBody.self, from: data) {
            throw RulesdError.server(code: body.error.code, message: body.error.message, detail: body.error.detail)
        }
        if result.succeeded {
            // Valid exit code but an unexpected shape: a contract bug, report it verbatim.
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                throw RulesdError.transport("ответ не совпал с контрактом: \(describe(error))")
            }
        }
        throw RulesdError.transport(result.combinedOutput)
    }

    private func withStagedFile<T: Sendable>(
        _ data: Data,
        named name: String,
        on server: ServerConfig,
        _ body: @Sendable (String) async throws -> T
    ) async throws -> T {
        let uploader = uploader
        let staging = try await uploader.makeStagingDirectory(on: server)
        do {
            let path = try staging.file(name)
            try await uploader.upload(data, to: path, mode: "0600", on: server)
            let value = try await body(path)
            try await uploader.cleanup(staging, on: server)
            return value
        } catch {
            try? await uploader.cleanup(staging, on: server)
            throw error
        }
    }
}
