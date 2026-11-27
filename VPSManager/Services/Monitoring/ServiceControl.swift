import Foundation

enum ServiceAction: String, CaseIterable, Sendable {
    case start, stop, restart

    var title: String {
        switch self {
        case .start: "Запустить"
        case .stop: "Остановить"
        case .restart: "Перезапустить"
        }
    }
}

enum ServiceControlError: LocalizedError {
    case invalidName(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let name): "Недопустимое имя: \(name)"
        case .failed(let message): message
        }
    }
}

/// Builds the remote shell commands for Docker / systemd management. Pure, so it can be unit-tested.
enum ServiceCommands {
    /// Wraps a command so it runs as root: directly when already root, otherwise via non-interactive `sudo`.
    static func asRoot(_ command: String) -> String {
        "if [ \"$(id -u)\" -eq 0 ]; then \(command); else sudo -n \(command); fi"
    }

    static func dockerAction(_ action: ServiceAction, container: String, docker: String = "docker") throws -> String {
        try validate(container: container)
        return "\(docker) \(action.rawValue) \(shellQuote(container)) 2>&1"
    }

    static func dockerLogs(container: String, tail: Int = 300, docker: String = "docker") throws -> String {
        try validate(container: container)
        return "\(docker) logs --tail \(max(1, tail)) --timestamps \(shellQuote(container)) 2>&1"
    }

    static func unitAction(_ action: ServiceAction, unit: String) throws -> String {
        try validate(unit: unit)
        return asRoot("systemctl \(action.rawValue) \(shellQuote(unit))") + " 2>&1"
    }

    static func unitResetFailed(unit: String) throws -> String {
        try validate(unit: unit)
        return asRoot("systemctl reset-failed \(shellQuote(unit))") + " 2>&1"
    }

    static func unitLogs(unit: String, lines: Int = 300) throws -> String {
        try validate(unit: unit)
        let journal = "journalctl -u \(shellQuote(unit)) -n \(max(1, lines)) --no-pager"
        // Members of adm/systemd-journal can read without sudo; fall back to sudo otherwise.
        return "\(journal) 2>&1 || sudo -n \(journal) 2>&1"
    }

    // MARK: Validation

    static func validate(container: String) throws {
        guard !container.isEmpty, container.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }) else {
            throw ServiceControlError.invalidName(container)
        }
    }

    static func validate(unit: String) throws {
        guard !unit.isEmpty, unit.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ":_.@\\-".contains($0)) }) else {
            throw ServiceControlError.invalidName(unit)
        }
    }
}

/// Runs Docker / systemd management commands on a server through the shared connection pool.
struct ServiceControl: Sendable {
    let pool: SSHConnectionPool

    /// Returns the command output; throws `ServiceControlError.failed` with that output on a non-zero exit.
    func perform(_ command: String, on server: ServerConfig, timeout: TimeInterval = 60) async throws -> String {
        let result = try await pool.run(command, on: server, timeout: timeout)
        guard result.succeeded else {
            let output = result.combinedOutput
            throw ServiceControlError.failed(output.isEmpty ? "Команда завершилась с кодом \(result.exitCode)" : output)
        }
        return result.combinedOutput
    }

    func containerAction(_ action: ServiceAction, id: String, on server: ServerConfig) async throws {
        _ = try await perform(ServiceCommands.dockerAction(action, container: id), on: server)
    }

    func containerLogs(id: String, on server: ServerConfig) async throws -> String {
        try await perform(ServiceCommands.dockerLogs(container: id), on: server)
    }

    func unitAction(_ action: ServiceAction, unit: String, on server: ServerConfig) async throws {
        _ = try await perform(ServiceCommands.unitAction(action, unit: unit), on: server)
    }

    func resetFailed(unit: String, on server: ServerConfig) async throws {
        _ = try await perform(ServiceCommands.unitResetFailed(unit: unit), on: server)
    }

    func unitLogs(unit: String, on server: ServerConfig) async throws -> String {
        try await perform(ServiceCommands.unitLogs(unit: unit), on: server)
    }
}
