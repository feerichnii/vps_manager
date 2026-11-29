import Foundation
import Observation

struct CommandRunItem: Identifiable, Sendable {
    enum State: Sendable {
        case running
        case finished(ExecResult)
        case failed(String)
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
            text += "# Ошибка: \(describe(error))\n"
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

/// Runs one command on several servers in parallel, collecting per-server results and logging each run.
@MainActor
@Observable
final class CommandRunner {
    private(set) var items: [CommandRunItem] = []
    private(set) var command = ""
    private(set) var isRunning = false

    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let logStore: LogStore

    init(pool: SSHConnectionPool, logStore: LogStore) {
        self.pool = pool
        self.logStore = logStore
    }

    func run(_ command: String, on servers: [ServerConfig], timeout: TimeInterval = 120) async {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !servers.isEmpty, !isRunning else { return }

        isRunning = true
        self.command = trimmed
        items = servers.map { CommandRunItem(server: $0, state: .running) }
        let pairs = items.map { ($0.id, $0.server) }
        let pool = pool
        let store = logStore

        await withTaskGroup(of: (UUID, CommandRunItem.State, URL?).self) { group in
            for (id, server) in pairs {
                group.addTask {
                    let started = Date()
                    let outcome: Result<ExecResult, Error>
                    do {
                        outcome = .success(try await pool.run(trimmed, on: server, timeout: timeout))
                    } catch {
                        outcome = .failure(error)
                    }
                    let url = CommandLogWriter.write(
                        command: trimmed, server: server, startedAt: started, outcome: outcome, store: store
                    )
                    switch outcome {
                    case .success(let result): return (id, .finished(result), url)
                    case .failure(let error): return (id, .failed(describe(error)), url)
                    }
                }
            }
            for await (id, state, url) in group {
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].state = state
                    items[index].logURL = url
                }
            }
        }
        isRunning = false
    }

    func clear() {
        guard !isRunning else { return }
        items = []
        command = ""
    }
}
