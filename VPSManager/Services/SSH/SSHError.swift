import Citadel
import Foundation

enum SSHError: LocalizedError, Equatable {
    case hostKeyMismatch(expected: String, actual: String)
    case hostKeyRejected
    case hostKeyUnverifiable
    case authenticationFailed
    case passwordAuthNotAllowed
    case keyAuthNotAllowed
    case connectionFailed(String)
    case timeout(String)
    case keyUnavailable(String)
    case noKeyConfigured

    var errorDescription: String? {
        switch self {
        case .hostKeyMismatch(let expected, let actual):
            "Отпечаток host key изменился! Ожидался \(expected), получен \(actual). Это может быть атака «человек посередине» либо переустановка сервера. Если вы уверены — сбросьте host key в настройках сервера."
        case .hostKeyRejected:
            "Host key сервера не подтверждён."
        case .hostKeyUnverifiable:
            "Для сервера не сохранён host key, а подтвердить его некому."
        case .authenticationFailed:
            "Аутентификация не удалась: неверный пароль либо ключ не принят сервером."
        case .passwordAuthNotAllowed:
            "Сервер не принимает вход по паролю."
        case .keyAuthNotAllowed:
            "Сервер не принимает вход по ключу."
        case .connectionFailed(let message):
            "Не удалось подключиться: \(message)"
        case .timeout(let what):
            "Время ожидания истекло: \(what)."
        case .keyUnavailable(let message):
            "SSH-ключ недоступен: \(message)"
        case .noKeyConfigured:
            "Для сервера не выбран SSH-ключ."
        }
    }

    /// Converts arbitrary errors (NIO, Citadel, Keychain) into something readable.
    static func map(_ error: Error) -> SSHError {
        if let ssh = error as? SSHError { return ssh }
        if let client = error as? SSHClientError {
            switch client {
            case .allAuthenticationOptionsFailed: return .authenticationFailed
            case .unsupportedPasswordAuthentication: return .passwordAuthNotAllowed
            case .unsupportedPrivateKeyAuthentication: return .keyAuthNotAllowed
            case .channelCreationFailed: return .connectionFailed("не удалось открыть SSH-канал")
            default: return .connectionFailed(String(describing: client))
            }
        }
        if error is InvalidHostKey { return .hostKeyRejected }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return .connectionFailed(String(cString: strerror(Int32(nsError.code))))
        }
        let description = String(describing: error)
        if description.contains("connectTimeout") || description.contains("ConnectTimeout") {
            return .connectionFailed("тайм-аут соединения")
        }
        if description.contains("connection refused") || description.contains("Connection refused") {
            return .connectionFailed("соединение отклонено")
        }
        return .connectionFailed(String(description.prefix(200)))
    }
}

func describe(_ error: Error) -> String {
    if let local = error as? LocalizedError, let description = local.errorDescription {
        return description
    }
    return SSHError.map(error).errorDescription ?? error.localizedDescription
}
