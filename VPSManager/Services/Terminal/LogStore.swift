import Foundation

struct LogFileInfo: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case session
        case command

        var title: String {
            switch self {
            case .session: "Терминал"
            case .command: "Команда"
            }
        }
    }

    var id: URL { url }
    let url: URL
    let kind: Kind
    let date: Date
    let size: Int
}

struct LogMatch: Identifiable, Hashable, Sendable {
    var id: String { "\(file.url.path):\(lineNumber)" }
    let file: LogFileInfo
    let lineNumber: Int
    let line: String
}

/// Log files on disk: `<root>/<server-name>-<id8>/<yyyyMMdd-HHmmss>-<kind>.log`.
struct LogStore: Sendable {
    let root: URL
    /// Read on every decision so changes in the settings screen apply immediately.
    let settings: @Sendable () -> LogSettings

    init(root: URL, settings: @escaping @Sendable () -> LogSettings = { LogSettings.load() }) {
        self.root = root
        self.settings = settings
    }

    static let shared = LogStore(
        root: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VPSManager/logs", isDirectory: true)
    )

    // MARK: Policy

    func isLogging(for server: ServerConfig) -> Bool { settings().isLogging(for: server.id) }

    // MARK: Permissions

    private static var privateDirectory: [FileAttributeKey: Any] { [.posixPermissions: 0o700] }

    /// Creates the log root (owner-only) and applies the backup-exclusion setting.
    func prepareRoot() {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: Self.privateDirectory)
        try? fm.setAttributes(Self.privateDirectory, ofItemAtPath: root.path)
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = settings().excludeFromBackup
        try? url.setResourceValues(values)
    }

    // MARK: Paths

    /// Directory for a server. A rename keeps using the existing directory (matched by the id suffix).
    func directory(for server: ServerConfig, create: Bool = true) -> URL {
        let suffix = "-" + server.id.uuidString.prefix(8).lowercased()
        let fm = FileManager.default
        if let existing = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.hasSuffix(suffix) }) {
            return existing
        }
        let url = root.appendingPathComponent(Self.sanitize(server.name) + suffix, isDirectory: true)
        if create {
            prepareRoot()
            try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: Self.privateDirectory)
        }
        return url
    }

    func newLogURL(for server: ServerConfig, kind: LogFileInfo.Kind, date: Date = .now) -> URL {
        let directory = directory(for: server)
        let stamp = Self.fileStamp.string(from: date)
        var url = directory.appendingPathComponent("\(stamp)-\(kind.rawValue).log")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(stamp)-\(kind.rawValue)-\(counter).log")
            counter += 1
        }
        return url
    }

    // MARK: Reading

    func list(for server: ServerConfig) -> [LogFileInfo] {
        let dir = directory(for: server, create: false)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return [] }
        return urls
            .filter { $0.pathExtension == "log" }
            .compactMap { url -> LogFileInfo? in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let name = url.deletingPathExtension().lastPathComponent
                let kind: LogFileInfo.Kind = name.contains("-command") ? .command : .session
                let date = Self.fileStamp.date(from: String(name.prefix(15))) ?? values?.contentModificationDate ?? .distantPast
                return LogFileInfo(url: url, kind: kind, date: date, size: values?.fileSize ?? 0)
            }
            .sorted { $0.date > $1.date }
    }

    /// Reads a log; huge files are cut to the last `maxBytes`.
    func read(_ url: URL, maxBytes: Int = 5_000_000) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var prefix = ""
        if size > UInt64(maxBytes) {
            try? handle.seek(toOffset: size - UInt64(maxBytes))
            prefix = "… (показаны последние \(maxBytes / 1_000_000) МБ)\n"
        } else {
            try? handle.seek(toOffset: 0)
        }
        let data = (try? handle.readToEnd()) ?? Data()
        return prefix + String(decoding: data, as: UTF8.self)
    }

    func delete(_ file: LogFileInfo) {
        try? FileManager.default.removeItem(at: file.url)
    }

    /// Case-insensitive substring search over all of a server's logs.
    func search(_ query: String, in server: ServerConfig, limit: Int = 500) -> [LogMatch] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        var matches: [LogMatch] = []
        for file in list(for: server) {
            let text = read(file.url)
            var number = 0
            text.enumerateLines { line, stop in
                number += 1
                if line.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    matches.append(LogMatch(file: file, lineNumber: number, line: line))
                    if matches.count >= limit { stop = true }
                }
            }
            if matches.count >= limit { break }
        }
        return matches
    }

    // MARK: Retention

    struct PruneResult: Equatable, Sendable {
        var removedByAge = 0
        var removedBySize = 0
        var removedTotal: Int { removedByAge + removedBySize }
    }

    /// Deletes logs older than the retention period, then the oldest ones above the per-server size cap.
    /// Also tightens permissions of everything already on disk (older versions created 0755 directories).
    @discardableResult
    func prune(now: Date = .now) -> PruneResult {
        let fm = FileManager.default
        var result = PruneResult()
        guard fm.fileExists(atPath: root.path) else { return result }
        prepareRoot()
        let config = settings()
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        let serverDirs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }

        for dir in serverDirs {
            try? fm.setAttributes(Self.privateDirectory, ofItemAtPath: dir.path)
            var files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [])
                .filter { $0.pathExtension == "log" }
                .map { url -> (url: URL, date: Date, size: Int) in
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    return (url, values?.contentModificationDate ?? now, values?.fileSize ?? 0)
                }

            if config.retentionDays > 0 {
                let cutoff = now.addingTimeInterval(-Double(config.retentionDays) * 86_400)
                for file in files where file.date < cutoff {
                    if (try? fm.removeItem(at: file.url)) != nil { result.removedByAge += 1 }
                }
                files.removeAll { $0.date < cutoff }
            }

            if config.maxMegabytesPerServer > 0 {
                var total = files.reduce(0) { $0 + $1.size }
                // A file written to in the last minute belongs to a live session; never delete it from under it.
                for file in files.sorted(by: { $0.date < $1.date }) where total > config.maxBytesPerServer {
                    if now.timeIntervalSince(file.date) < 60 { continue }
                    if (try? fm.removeItem(at: file.url)) != nil {
                        total -= file.size
                        result.removedBySize += 1
                    }
                }
            }
        }
        return result
    }

    // MARK: Helpers

    static func sanitize(_ name: String) -> String {
        let cleaned = name.map { ch -> Character in
            (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".") ? ch : "_"
        }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return result.isEmpty ? "server" : String(result.prefix(40))
    }

    static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()
}
