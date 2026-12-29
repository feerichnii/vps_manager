import Foundation

/// A mutation the app is about to send with a client operation ID. Written to disk before the SSH call: if the app
/// dies or the answer is lost, the next launch still knows which ID to ask the server about. No secrets inside.
struct OperationIntent: Codable, Equatable, Sendable, Identifiable {
    var id: String // the operation ID, the same the server stores
    var serverID: UUID
    var serverName: String
    var host: String
    var port: Int
    var kind: String // apply | rollback
    var params: String // "history=<id>" or ""
    var startedAt: Date
}

/// One JSON file per intent in a 0700 directory. An intent is removed only on a definite answer from the server
/// (committed, rolled back, rejected, recovery required); an unknown outcome keeps it for the next launch.
struct OperationIntentStore: Sendable {
    let directory: URL

    static var standard: OperationIntentStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return OperationIntentStore(directory: support.appending(path: "VPSManager/operation-intents"))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Durable: the file and the directory are synced before the call returns.
    func record(_ intent: OperationIntent) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path(percentEncoded: false))
        let url = fileURL(intent.id)
        let temporary = URL(fileURLWithPath: url.path(percentEncoded: false) + ".tmp")
        let data = try Self.encoder.encode(intent)
        let fd = open(temporary.path(percentEncoded: false), O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let n = write(fd, bytes.baseAddress! + written, bytes.count - written)
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written += n
            }
        }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard rename(temporary.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let dir = open(directory.path(percentEncoded: false), O_RDONLY)
        if dir >= 0 {
            _ = fsync(dir)
            close(dir)
        }
    }

    /// Called on a definite outcome. Missing file is fine.
    func finish(_ id: String) {
        try? FileManager.default.removeItem(at: fileURL(id))
    }

    enum LoadResult: Sendable {
        case loaded([OperationIntent])
        /// The directory could not be listed or a file could not be read: the list is incomplete, not empty.
        case unreadable(String)
    }

    func load() -> LoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path(percentEncoded: false)) else { return .loaded([]) }
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            return .unreadable(describe(error))
        }
        var intents: [OperationIntent] = []
        for url in files where url.pathExtension == "json" {
            do {
                intents.append(try Self.decoder.decode(OperationIntent.self, from: Data(contentsOf: url)))
            } catch {
                return .unreadable("\(url.lastPathComponent): \(describe(error))")
            }
        }
        return .loaded(intents.sorted { $0.startedAt < $1.startedAt })
    }

    private func fileURL(_ id: String) -> URL {
        directory.appending(path: id + ".json")
    }
}
