import Foundation
import SQLite3
import SwiftData

/// Where the SwiftData store lives and how data from earlier versions gets there.
///
/// Up to 0.3 the app used `ModelConfiguration()`, i.e. the shared `~/Library/Application Support/default.store`
/// that any non-sandboxed SwiftData app may use. The store now has its own file. On the first launch the old one is
/// copied over if (and only if) it is ours: a consistent `sqlite3_backup` snapshot, opened with the current schema,
/// record counts compared, then an atomic rename. The old file is never deleted or modified.
struct StorageBootstrap {
    struct Locations: Equatable, Sendable {
        var store: URL
        var legacy: URL

        var directory: URL { store.deletingLastPathComponent() }
        var marker: URL { directory.appendingPathComponent("migration.json") }
        var temporary: URL { directory.appendingPathComponent(store.lastPathComponent + ".migrating") }

        static var standard: Locations {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return Locations(
                store: support.appendingPathComponent("VPSManager/VPSManager.store"),
                legacy: support.appendingPathComponent("default.store")
            )
        }
    }

    struct Counts: Codable, Equatable, Sendable {
        var servers: Int
        var keys: Int
        var chains: Int
        var nodes: Int
    }

    enum Outcome: Equatable, Sendable {
        /// Nothing to migrate: a new empty store will be created.
        case fresh
        /// The store already exists; nothing was touched.
        case existing
        case migrated(Counts)
        /// `default.store` belongs to another app: left alone, a new empty store will be created.
        case skippedForeign
        /// The app must not open (and so create) the store: data exists but could not be brought over.
        case failed(String)

        var canOpenStore: Bool {
            if case .failed = self { return false }
            return true
        }
    }

    struct Marker: Codable, Equatable {
        var version = 1
        var source: String
        var counts: Counts
        var migratedAt: Date
    }

    /// Consistent copy of a SQLite database; injected by tests to simulate a full disk.
    typealias Snapshot = (_ source: URL, _ destination: URL) throws -> Void

    let locations: Locations
    var snapshot: Snapshot = SQLiteFile.backup
    var fileManager: FileManager = .default

    /// Run before the `ModelContainer` is created.
    func prepare() -> Outcome {
        do {
            try fileManager.createDirectory(at: locations.directory, withIntermediateDirectories: true)
        } catch {
            return .failed("Не удалось создать каталог данных \(locations.directory.path): \(error.localizedDescription)")
        }
        // An interrupted migration leaves only the temporary file: the rename is the commit point.
        removeTemporary()
        if fileManager.fileExists(atPath: locations.store.path) { return .existing }
        guard fileManager.fileExists(atPath: locations.legacy.path) else { return .fresh }
        return migrate(from: locations.legacy)
    }

    /// "Открыть резервную копию…": brings a user-chosen store in. An existing (unopenable) store is moved aside first.
    func importBackup(from source: URL) -> Outcome {
        let sourcePath = source.standardizedFileURL.path
        let activePath = locations.store.standardizedFileURL.path
        if sourcePath == activePath || sourcePath == activePath + "-wal" || sourcePath == activePath + "-shm" {
            return .failed("Выбран текущий файл базы. Выберите резервную копию .store.")
        }
        do {
            try fileManager.createDirectory(at: locations.directory, withIntermediateDirectories: true)
            removeTemporary()
        } catch {
            return .failed("Не удалось подготовить каталог данных: \(error.localizedDescription)")
        }
        let sourceCounts: Counts
        switch prepareMigratedStore(from: source, to: locations.temporary) {
        case .skippedForeign:
            removeTemporary()
            return .failed("Выбранный файл не похож на базу VPS Manager.")
        case .failed(let reason):
            removeTemporary()
            return .failed(reason)
        case .ready(let counts):
            sourceCounts = counts
        }

        var moved: [(from: URL, to: URL)] = []
        do {
            moved = try moveCurrentStoreAside(tag: UUID().uuidString.lowercased())
            guard rename(locations.temporary.path, locations.store.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            removeTemporary()
            writeMarker(source: source.path, counts: sourceCounts)
            return .migrated(sourceCounts)
        } catch {
            rollbackMoves(moved)
            removeTemporary()
            return .failed(Self.reason(error))
        }
    }

    // MARK: - Steps

    private func migrate(from source: URL) -> Outcome {
        switch prepareMigratedStore(from: source, to: locations.temporary) {
        case .skippedForeign:
            removeTemporary()
            return .skippedForeign
        case .failed(let reason):
            removeTemporary()
            return .failed(reason)
        case .ready(let counts):
            guard rename(locations.temporary.path, locations.store.path) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                removeTemporary()
                return .failed(Self.reason(error))
            }
            removeTemporary()
            writeMarker(source: source.path, counts: counts)
            return .migrated(counts)
        }
    }

    private func removeTemporary() {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? fileManager.removeItem(atPath: locations.temporary.path + suffix)
        }
    }

    private enum PreparedStore {
        case skippedForeign
        case failed(String)
        case ready(Counts)
    }

    /// Validates `source` and writes a self-contained SQLite file to `destination`.
    private func prepareMigratedStore(from source: URL, to destination: URL) -> PreparedStore {
        let sourceCounts: Counts
        do {
            let tables = try SQLiteFile.tables(at: source)
            // Tables of `Server` and `SSHKeyRecord`, present since the first release.
            guard tables.contains("ZSERVER"), tables.contains("ZSSHKEYRECORD") else { return .skippedForeign }
            sourceCounts = try SQLiteFile.counts(at: source, tables: tables)
            try snapshot(source, destination)
            let copied = try Self.countWithCurrentSchema(at: destination)
            guard copied == sourceCounts else {
                return .failed("Перенос не сошёлся: в старой базе \(Self.describe(sourceCounts)), в копии \(Self.describe(copied)). Старая база не изменена.")
            }
            // One self-contained file, so that the final rename is a single atomic step.
            try SQLiteFile.collapseWAL(at: destination)
            return .ready(sourceCounts)
        } catch {
            if let posix = error as? POSIXError, posix.code == .ENOENT {
                return .failed("Старая база \(source.path) не читается: \(error.localizedDescription). Она не изменена.")
            }
            if let failure = error as? SQLiteFile.Failure, failure.code == SQLITE_CANTOPEN {
                return .failed("Старая база \(source.path) не читается: \(error.localizedDescription). Она не изменена.")
            }
            return .failed(Self.reason(error))
        }
    }

    private func writeMarker(source: String, counts: Counts) {
        let marker = Marker(source: source, counts: counts, migratedAt: .now)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Informational only: the store file itself is the proof that the migration finished.
        try? encoder.encode(marker).write(to: locations.marker, options: .atomic)
    }

    private func moveCurrentStoreAside(tag: String) throws -> [(from: URL, to: URL)] {
        var moved: [(from: URL, to: URL)] = []
        for suffix in ["", "-wal", "-shm"] {
            let from = URL(fileURLWithPath: locations.store.path + suffix)
            guard fileManager.fileExists(atPath: from.path) else { continue }
            let to = URL(fileURLWithPath: locations.store.path + ".broken-\(tag)" + suffix)
            do {
                try fileManager.moveItem(at: from, to: to)
                moved.append((from, to))
            } catch {
                rollbackMoves(moved)
                throw error
            }
        }
        return moved
    }

    private func rollbackMoves(_ moved: [(from: URL, to: URL)]) {
        for pair in moved.reversed() {
            if fileManager.fileExists(atPath: pair.to.path) {
                try? fileManager.moveItem(at: pair.to, to: pair.from)
            }
        }
    }

    private static func countWithCurrentSchema(at url: URL) throws -> Counts {
        let schema = AppSchema.current
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let context = ModelContext(container)
        return Counts(
            servers: try context.fetchCount(FetchDescriptor<Server>()),
            keys: try context.fetchCount(FetchDescriptor<SSHKeyRecord>()),
            chains: try context.fetchCount(FetchDescriptor<Chain>()),
            nodes: try context.fetchCount(FetchDescriptor<ChainNode>())
        )
    }

    private static func describe(_ counts: Counts) -> String {
        "серверов \(counts.servers), ключей \(counts.keys), цепочек \(counts.chains), узлов \(counts.nodes)"
    }

    static func reason(_ error: Error) -> String {
        if isOutOfSpace(error) {
            return "Недостаточно места на диске для переноса данных. Освободите место и нажмите «Повторить». Старая база не изменена."
        }
        return "Не удалось перенести данные: \(error.localizedDescription). Старая база не изменена."
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return true }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return true }
        if let sqlite = error as? SQLiteFile.Failure, sqlite.code == SQLITE_FULL { return true }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)
    }
}

/// The few raw SQLite operations the bootstrap needs; everything else goes through SwiftData.
enum SQLiteFile {
    struct Failure: LocalizedError {
        var code: Int32
        var message: String
        var errorDescription: String? { "SQLite \(code): \(message)" }
    }

    private static func open(_ url: URL, flags: Int32) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw Failure(code: rc, message: message)
        }
        return db
    }

    private static func failure(_ db: OpaquePointer, _ rc: Int32) -> Failure {
        Failure(code: rc, message: String(cString: sqlite3_errmsg(db)))
    }

    private static func query(_ db: OpaquePointer, _ sql: String, row: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        var rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else { throw failure(db, rc) }
        defer { sqlite3_finalize(statement) }
        while true {
            rc = sqlite3_step(statement)
            if rc == SQLITE_ROW { row(statement); continue }
            if rc == SQLITE_DONE { return }
            throw failure(db, rc)
        }
    }

    static func tables(at url: URL) throws -> Set<String> {
        let db = try open(url, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(db) }
        var names = Set<String>()
        try query(db, "SELECT name FROM sqlite_master WHERE type = 'table'") { row in
            if let text = sqlite3_column_text(row, 0) { names.insert(String(cString: text)) }
        }
        return names
    }

    static func counts(at url: URL, tables: Set<String>) throws -> StorageBootstrap.Counts {
        let db = try open(url, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(db) }
        func count(_ table: String) throws -> Int {
            // Tables added in later versions are simply absent in older stores.
            guard tables.contains(table) else { return 0 }
            var value = 0
            try query(db, "SELECT COUNT(*) FROM \(table)") { value = Int(sqlite3_column_int64($0, 0)) }
            return value
        }
        return .init(servers: try count("ZSERVER"), keys: try count("ZSSHKEYRECORD"),
                     chains: try count("ZCHAIN"), nodes: try count("ZCHAINNODE"))
    }

    /// Online backup: a consistent copy that includes pages still in the WAL, without touching the source.
    static func backup(from source: URL, to destination: URL) throws {
        let src = try open(source, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(src) }
        let dst = try open(destination, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close(dst) }
        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            throw failure(dst, sqlite3_errcode(dst))
        }
        let rc = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE else { throw Failure(code: rc, message: String(cString: sqlite3_errstr(rc))) }
        guard finish == SQLITE_OK else { throw failure(dst, finish) }
    }

    /// Folds the WAL into the main file and switches to a rollback journal (SwiftData turns WAL back on when it opens).
    static func collapseWAL(at url: URL) throws {
        let db = try open(url, flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(db) }
        var mode = ""
        try query(db, "PRAGMA journal_mode = DELETE") { row in
            if let text = sqlite3_column_text(row, 0) { mode = String(cString: text) }
        }
        guard mode.lowercased() == "delete" else {
            throw Failure(code: SQLITE_BUSY, message: "journal_mode is still \(mode)")
        }
    }
}
