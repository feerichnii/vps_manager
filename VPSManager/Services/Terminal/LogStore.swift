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

    static let shared = LogStore(
        root: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VPSManager/logs", isDirectory: true)
    )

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
        if create { try? fm.createDirectory(at: url, withIntermediateDirectories: true) }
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
