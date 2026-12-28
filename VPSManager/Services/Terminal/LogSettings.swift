import Foundation

/// User-facing logging preferences, stored in UserDefaults (no SwiftData schema change).
///
/// Per-server "do not log" overrides live in a `UUID -> Bool` dictionary for the same reason.
struct LogSettings: Equatable, Sendable {
    enum Key {
        static let enabled = "logs.enabled"
        static let retentionDays = "logs.retentionDays"
        static let maxMegabytes = "logs.maxMegabytesPerServer"
        static let maskSecrets = "logs.maskSecrets"
        static let excludeFromBackup = "logs.excludeFromBackup"
        static let disabledServers = "logs.disabledServers"
    }

    /// Master switch: when off, no log file is created at all.
    var enabled = true
    /// Files older than this are deleted. 0 keeps logs forever.
    var retentionDays = 30
    /// Per-server size cap in megabytes (oldest files go first; one file stops growing at the cap). 0 means unlimited.
    var maxMegabytesPerServer = 200
    /// Best-effort masking of well-known secret formats before writing.
    var maskSecrets = true
    var excludeFromBackup = true
    /// Servers whose logging was switched off individually.
    var disabledServers: Set<UUID> = []

    static let retentionChoices = [7, 30, 90, 0]

    var maxBytesPerServer: Int { maxMegabytesPerServer * 1_048_576 }

    func isLogging(for serverID: UUID) -> Bool {
        enabled && !disabledServers.contains(serverID)
    }

    static func load(from defaults: UserDefaults = .standard) -> LogSettings {
        var s = LogSettings()
        if defaults.object(forKey: Key.enabled) != nil { s.enabled = defaults.bool(forKey: Key.enabled) }
        if defaults.object(forKey: Key.retentionDays) != nil { s.retentionDays = defaults.integer(forKey: Key.retentionDays) }
        if defaults.object(forKey: Key.maxMegabytes) != nil { s.maxMegabytesPerServer = defaults.integer(forKey: Key.maxMegabytes) }
        if defaults.object(forKey: Key.maskSecrets) != nil { s.maskSecrets = defaults.bool(forKey: Key.maskSecrets) }
        if defaults.object(forKey: Key.excludeFromBackup) != nil { s.excludeFromBackup = defaults.bool(forKey: Key.excludeFromBackup) }
        let stored = defaults.dictionary(forKey: Key.disabledServers) as? [String: Bool] ?? [:]
        s.disabledServers = Set(stored.compactMap { $0.value ? UUID(uuidString: $0.key) : nil })
        return s
    }

    static func setLogging(_ on: Bool, for serverID: UUID, in defaults: UserDefaults = .standard) {
        var stored = defaults.dictionary(forKey: Key.disabledServers) as? [String: Bool] ?? [:]
        if on { stored.removeValue(forKey: serverID.uuidString) } else { stored[serverID.uuidString] = true }
        defaults.set(stored, forKey: Key.disabledServers)
    }
}

/// Line-by-line masking of secrets that commonly show up in terminal output. Best effort, not a guarantee:
/// a secret split across lines or in an unknown format is written as is.
struct SecretMasker: Sendable {
    static let placeholder = "[скрыто]"

    private var insidePrivateKey = false

    private static let rules: [(NSRegularExpression, String)] = {
        func rx(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
        let hidden = placeholder
        return [
            (rx(#"\b(?:AKIA|ASIA|AGPA|AIDA|AROA)[0-9A-Z]{16}\b"#), hidden),
            (rx(#"\bgh[pousr]_[A-Za-z0-9]{20,}\b"#), hidden),
            (rx(#"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#), hidden),
            (rx(#"\bglpat-[A-Za-z0-9_\-]{16,}\b"#), hidden),
            (rx(#"\bxox[abposr]-[A-Za-z0-9\-]{10,}\b"#), hidden),
            (rx(#"\bsk-[A-Za-z0-9_\-]{20,}\b"#), hidden),
            (rx(#"(?i)\b(Authorization\s*:\s*(?:Bearer|Basic|Token)\s+)\S+"#), "$1\(hidden)"),
            (rx(#"(?i)((?:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)\s*[=:]\s*)(?:"[^"]*"|'[^']*'|\S+)"#), "$1\(hidden)"),
            (rx(#"(?i)(\s--?(?:password|passwd|token|secret)(?:\s+|=))\S+"#), "$1\(hidden)"),
            // Credentials in a URL. The host stays visible; user and password do not.
            (rx(#"(?i)\b([a-z][a-z0-9+.-]*://)([^/\s:@]+):([^/\s@]+)@"#), "$1\(hidden):\(hidden)@"),
        ]
    }()

    /// Masks one line. A `-----BEGIN … PRIVATE KEY-----` block is hidden until its END line.
    mutating func mask(_ line: String) -> String {
        if insidePrivateKey {
            if line.contains("-----END") && line.contains("PRIVATE KEY") { insidePrivateKey = false }
            return Self.placeholder + " (приватный ключ)"
        }
        if line.contains("-----BEGIN") && line.contains("PRIVATE KEY") {
            if !(line.contains("-----END")) { insidePrivateKey = true }
            return Self.placeholder + " (приватный ключ)"
        }
        var result = line
        for (regex, template) in Self.rules {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }

    /// Convenience for multi-line text (each call starts from a clean state).
    static func mask(text: String) -> String {
        var masker = SecretMasker()
        var lines: [String] = []
        text.enumerateLines { line, _ in lines.append(masker.mask(line)) }
        return lines.joined(separator: "\n")
    }
}
