import Foundation
import Observation

struct CommandRunItem: Identifiable, Sendable {
    enum State: Sendable {
        /// Waiting for a free slot (at most `CommandRunner.maxConcurrent` servers run at once).
        case queued
        case running
        case finished(ExecResult)
        case failed(String)
        case cancelled
        /// Not started on purpose, e.g. the canary server failed.
        case skipped(String)

        var isActive: Bool {
            switch self {
            case .queued, .running: true
            default: false
            }
        }
    }

    let id = UUID()
    let server: ServerConfig
    var state: State
    var logURL: URL?
}

/// Writes the outcome of an ad-hoc command into the server's log directory.
enum CommandLogWriter {
    static func write(
        command: String,
        server: ServerConfig,
        startedAt: Date,
        outcome: Result<ExecResult, Error>,
        store: LogStore
    ) -> URL? {
        guard store.isLogging(for: server) else { return nil }
        let settings = store.settings()
        var masker: SecretMasker? = settings.maskSecrets ? SecretMasker() : nil
        func protect(_ line: String) -> String {
            guard masker != nil else { return line }
            return masker!.mask(line)
        }
        let url = store.newLogURL(for: server, kind: .command, date: startedAt)
        let stampFormatter = DateFormatter()
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        stampFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let finished = stampFormatter.string(from: Date())

        var text = "# Сервер: \(server.name) (\(server.address))\n"
        text += "# Начало: \(stampFormatter.string(from: startedAt))\n"
        text += "# Команда:\n"
        text += command.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "#   \(protect(String($0)))\n" }.joined()
        if settings.maskSecrets { masker = SecretMasker() }

        switch outcome {
        case .success(let result):
            var out = TerminalLogFormatter()
            var lines = out.feed(Data(result.stdout.utf8))
            if let rest = out.flush() { lines.append(rest) }
            text += lines.map { "[\(finished)] \(protect($0))\n" }.joined()

            var err = TerminalLogFormatter()
            var errLines = err.feed(Data(result.stderr.utf8))
            if let rest = err.flush() { errLines.append(rest) }
            masker = settings.maskSecrets ? SecretMasker() : nil
            text += errLines.map { "[\(finished)] [stderr] \(protect($0))\n" }.joined()

            if result.truncated { text += "# Вывод обрезан (слишком большой)\n" }
            text += "# Код возврата: \(result.exitCode), длительность: \(String(format: "%.1f", result.duration)) с\n"
        case .failure(let error):
            text += "# Ошибка: \(protect(describe(error)))\n"
        }
        if settings.maskSecrets { text += "# Маскирование секретов включено; это не гарантия.\n" }

        // Honor the per-server size cap for a single command log too.
        if settings.maxBytesPerServer > 0, text.utf8.count > settings.maxBytesPerServer {
            text = String(decoding: text.utf8.prefix(settings.maxBytesPerServer), as: UTF8.self)
                + "\n# Лог обрезан по лимиту размера\n"
        }

        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            return nil
        }
    }
}

/// Commands that deserve a second look before they hit several servers at once.
enum DangerousCommand {
    private static let rules: [(label: String, pattern: String)] = [
        ("рекурсивное удаление (rm -rf)", #"\brm\s+(?:-[a-zA-Z]*\s+)*(?:-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)\b"#),
        ("перезагрузка или выключение", #"(?:^|[\s;&|(])(?:reboot|shutdown|poweroff|halt)\b"#),
        ("форматирование диска (mkfs)", #"\bmkfs(?:\.[a-z0-9]+)?\b"#),
        ("запись на устройство (dd of=)", #"\bdd\b[^\n]*\bof="#),
        ("остановка sshd", #"\bsystemctl\s+(?:stop|disable|mask)\s+(?:ssh|sshd)(?:\.service)?\b"#),
        ("сброс правил iptables", #"\biptables\b[^\n;|&]*\s(?:-F|--flush)\b"#),
        ("сброс правил nftables", #"\bnft\s+flush\s+ruleset\b"#),
        ("fork-бомба", #":\(\)\s*\{"#),
    ]

    /// Human-readable reasons why `command` looks dangerous (empty if nothing matches).
    static func reasons(in command: String) -> [String] {
        rules.compactMap { rule in
            command.range(of: rule.pattern, options: .regularExpression) != nil ? rule.label : nil
        }
    }
}

/// Runs one command on several servers with a concurrency limit, per-server and global cancellation and an
/// optional canary mode, logging each run.
@MainActor
@Observable
final class CommandRunner {
    enum Mode: Sendable {
        case all
        /// Run on the first server alone; the rest only start if it exits with code 0.
        case canaryFirst
    }

    /// Default number of servers that execute the command at the same time.
    static let defaultMaxConcurrent = 8

    private(set) var items: [CommandRunItem] = []
    private(set) var command = ""
    private(set) var isRunning = false

    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let logStore: LogStore
    @ObservationIgnored private let maxConcurrent: Int
    @ObservationIgnored private var tasks: [UUID: Task<Result<ExecResult, Error>, Never>] = [:]
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var waiting: [UUID] = []
    @ObservationIgnored private var cancelRequested: Set<UUID> = []

    init(pool: SSHConnectionPool, logStore: LogStore, maxConcurrent: Int = CommandRunner.defaultMaxConcurrent) {
        self.pool = pool
        self.logStore = logStore
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func run(
        _ command: String,
        on servers: [ServerConfig],
        timeout: TimeInterval = 120,
        mode: Mode = .all
    ) async {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !servers.isEmpty, !isRunning else { return }

        isRunning = true
        stopRequested = false
        self.command = trimmed
        items = servers.map { CommandRunItem(server: $0, state: .queued) }
        let ids = items.map(\.id)

        switch mode {
        case .all:
            await execute(ids, command: trimmed, timeout: timeout)
        case .canaryFirst where ids.count > 1:
            await execute([ids[0]], command: trimmed, timeout: timeout)
            let passed: Bool
            if case .finished(let result) = state(of: ids[0]) { passed = result.succeeded } else { passed = false }
            if passed {
                await execute(Array(ids.dropFirst()), command: trimmed, timeout: timeout)
            } else {
                for id in ids.dropFirst() where state(of: id)?.isActive == true {
                    update(id, .skipped("Проверка на первом сервере не прошла, запуск на остальных отменён."))
                }
            }
        case .canaryFirst:
            await execute(ids, command: trimmed, timeout: timeout)
        }
        tasks.removeAll()
        cancelRequested.removeAll()
        isRunning = false
    }

    /// Stops everything: queued servers are cancelled, running ones are interrupted.
    func cancelAll() {
        guard isRunning else { return }
        stopRequested = true
        for item in items where item.state.isActive { cancel(item.id) }
    }

    /// Cancels one server. A queued server never starts; a running one is interrupted.
    func cancel(_ id: UUID) {
        switch state(of: id) {
        case .queued?:
            update(id, .cancelled)
        case .running?:
            // Cancelling closes the channel, which can look like a normal exit: remember that the user asked for it.
            cancelRequested.insert(id)
            tasks[id]?.cancel()
        default:
            break
        }
    }

    func clear() {
        guard !isRunning else { return }
        items = []
        command = ""
    }

    // MARK: - Scheduling

    private func state(of id: UUID) -> CommandRunItem.State? {
        items.first { $0.id == id }?.state
    }

    private func update(_ id: UUID, _ state: CommandRunItem.State, logURL: URL? = nil) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
        if let logURL { items[index].logURL = logURL }
    }

    /// Worker pool: at most `maxConcurrent` servers run at a time; workers pull the next queued server.
    private func execute(_ ids: [UUID], command: String, timeout: TimeInterval) async {
        waiting = ids
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(maxConcurrent, ids.count) {
                group.addTask { await self.worker(command: command, timeout: timeout) }
            }
        }
        // Servers that never got a slot because of "cancel all".
        for id in ids {
            if case .queued? = state(of: id) { update(id, .cancelled) }
        }
    }

    private func worker(command: String, timeout: TimeInterval) async {
        while !stopRequested, let id = nextWaiting() {
            await runOne(id, command: command, timeout: timeout)
        }
    }

    /// Next server that is still queued (ones cancelled while waiting are skipped).
    private func nextWaiting() -> UUID? {
        while !waiting.isEmpty {
            let id = waiting.removeFirst()
            if case .queued? = state(of: id) { return id }
        }
        return nil
    }

    private func runOne(_ id: UUID, command: String, timeout: TimeInterval) async {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let server = item.server
        update(id, .running)

        let pool = pool
        let started = Date()
        let task = Task.detached { () -> Result<ExecResult, Error> in
            do { return .success(try await pool.run(command, on: server, timeout: timeout)) } catch { return .failure(error) }
        }
        tasks[id] = task
        let outcome = await task.value
        tasks[id] = nil

        let wasCancelled = cancelRequested.remove(id) != nil || { if case .failure(let e) = outcome { return e is CancellationError }; return false }()
        let finalOutcome: Result<ExecResult, Error> = wasCancelled ? .failure(CommandCancelled()) : outcome
        let url = CommandLogWriter.write(
            command: command, server: server, startedAt: started, outcome: finalOutcome, store: logStore
        )
        switch finalOutcome {
        case .success(let result): update(id, .finished(result), logURL: url)
        case .failure(let error) where error is CommandCancelled: update(id, .cancelled, logURL: url)
        case .failure(let error): update(id, .failed(describe(error)), logURL: url)
        }
    }
}

private struct CommandCancelled: LocalizedError {
    var errorDescription: String? { "Отменено пользователем." }
}
