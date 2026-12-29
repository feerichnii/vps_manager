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
        /// Write-ahead record of an import: which files were moved where. Exists only while a swap is in flight.
        var swapManifest: URL { directory.appendingPathComponent("import-swap.json") }
        /// Taken for the duration of prepare/import: a second instance must not race the swap.
        var lock: URL { directory.appendingPathComponent("bootstrap.lock") }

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
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locations.directory.path)
        } catch {
            return .failed("Не удалось создать каталог данных \(locations.directory.path): \(error.localizedDescription)")
        }
        guard let lock = BootstrapLock.take(at: locations.lock, fileManager: fileManager) else {
            return .failed("Данные уже открывает другой экземпляр VPS Manager. Закройте его и нажмите «Повторить».")
        }
        defer { lock.release() }
        // An import interrupted mid-swap is finished or undone from its manifest before anything is cleaned up.
        if let outcome = reconcileSwap() { return outcome }
        // An interrupted migration leaves only the temporary file: the rename is the commit point.
        removeTemporary()
        if fileManager.fileExists(atPath: locations.store.path) { return .existing }
        guard fileManager.fileExists(atPath: locations.legacy.path) else { return .fresh }
        return migrate(from: locations.legacy)
    }

    /// The files of one import swap, recorded before the first move so that a crash between the moves can be
    /// finished (candidate complete) or undone (candidate gone) on the next launch. Never silently fresh.
    struct SwapManifest: Codable, Equatable {
        var version = 1
        var tag: String
        var source: String
        var counts: Counts
        var startedAt: Date
    }

    /// Returns an outcome only when a swap had to be resolved and that resolution is the answer for this launch.
    private func reconcileSwap() -> Outcome? {
        guard fileManager.fileExists(atPath: locations.swapManifest.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: locations.swapManifest),
              let manifest = try? decoder.decode(SwapManifest.self, from: data) else {
            return .failed("Запись о прерванном импорте \(locations.swapManifest.path) не читается. Разберите каталог данных вручную: файлы .broken-* — прежняя база, .migrating — проверенная копия.")
        }
        let storeExists = fileManager.fileExists(atPath: locations.store.path)
        let candidateExists = fileManager.fileExists(atPath: locations.temporary.path)
        let backups = ["", "-wal", "-shm"].map { URL(fileURLWithPath: locations.store.path + ".broken-\(manifest.tag)" + $0) }
        let backupExists = fileManager.fileExists(atPath: backups[0].path)
        switch (storeExists, candidateExists, backupExists) {
        case (true, false, _):
            // The rename happened; only the manifest was left behind.
            try? fileManager.removeItem(at: locations.swapManifest)
            return nil
        case (false, true, _):
            // Moved aside, not yet renamed: the candidate was validated before the manifest was written. Finish.
            // A crash between the moves leaves the old -wal/-shm in place; SQLite would replay them into the new store.
            do {
                _ = try moveCurrentStoreAside(tag: manifest.tag)
            } catch {
                return .failed("Прерванный импорт не завершён: \(error.localizedDescription). Проверенная копия лежит в \(locations.temporary.path).")
            }
            guard rename(locations.temporary.path, locations.store.path) == 0 else {
                return .failed("Прерванный импорт не завершён: \(String(cString: strerror(errno))). Проверенная копия лежит в \(locations.temporary.path).")
            }
            try? fileManager.removeItem(at: locations.swapManifest)
            writeMarker(source: manifest.source, counts: manifest.counts)
            return .migrated(manifest.counts)
        case (false, false, true), (true, true, _):
            // Undo: the old files come back under their names, sidecars first, so a crash midway lands here again.
            // With both stores present the swap never moved the store; the stale candidate goes afterwards.
            guard rollbackMoves(swapPairs(tag: manifest.tag)) else {
                return .failed("Прерванный импорт не отменён. Прежняя база — файлы \(backups[0].path)*.")
            }
            try? fileManager.removeItem(at: locations.swapManifest)
            return nil
        case (false, false, false):
            return .failed("После прерванного импорта нет ни базы, ни копии, ни прежних файлов (\(manifest.tag)). Восстановите из резервной копии.")
        }
    }

    /// An interrupted swap that left no files at all has nothing to protect: a new import may replace its record.
    private func swapLeftNothing() -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: locations.swapManifest),
              let manifest = try? decoder.decode(SwapManifest.self, from: data) else { return false }
        let files = [locations.temporary] + swapPairs(tag: manifest.tag).flatMap { [$0.from, $0.to] }
        return !files.contains { fileManager.fileExists(atPath: $0.path) }
    }

    /// "Открыть резервную копию…": brings a user-chosen store in. An existing (unopenable) store is moved aside first.
    func importBackup(from source: URL) -> Outcome {
        if isActiveStoreFile(source) {
            return .failed("Выбран текущий файл базы. Выберите резервную копию .store.")
        }
        do {
            try fileManager.createDirectory(at: locations.directory, withIntermediateDirectories: true)
        } catch {
            return .failed("Не удалось подготовить каталог данных: \(error.localizedDescription)")
        }
        guard let lock = BootstrapLock.take(at: locations.lock, fileManager: fileManager) else {
            return .failed("Данные уже открывает другой экземпляр VPS Manager. Закройте его и повторите.")
        }
        defer { lock.release() }
        if let pending = reconcileSwap(), case .failed = pending, !swapLeftNothing() { return pending }
        removeTemporary()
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

        let tag = UUID().uuidString.lowercased()
        let manifest = SwapManifest(tag: tag, source: source.path, counts: sourceCounts, startedAt: .now)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(to: locations.swapManifest, options: .atomic)
        } catch {
            removeTemporary()
            return .failed("Запись о замене базы не создана, ничего не изменено: \(error.localizedDescription)")
        }
        do {
            _ = try moveCurrentStoreAside(tag: tag)
            guard rename(locations.temporary.path, locations.store.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try? fileManager.removeItem(at: locations.swapManifest)
            removeTemporary()
            writeMarker(source: source.path, counts: sourceCounts)
            return .migrated(sourceCounts)
        } catch {
            // The tag is unique to this swap, so every file carrying it was moved by it, even by a partial move.
            let undone = rollbackMoves(swapPairs(tag: tag))
            removeTemporary()
            if undone {
                try? fileManager.removeItem(at: locations.swapManifest)
                return .failed(Self.reason(error))
            }
            return .failed("Импорт не удался (\(error.localizedDescription)), и прежняя база не вернулась на место. Она сохранена как \(locations.store.path).broken-\(tag); следующий запуск попробует вернуть её сам.")
        }
    }

    /// The chosen file is the active store or one of its sidecars, by path or by file identity (aliases, hard links).
    private func isActiveStoreFile(_ source: URL) -> Bool {
        let sourcePath = source.standardizedFileURL.resolvingSymlinksInPath().path
        for suffix in ["", "-wal", "-shm"] {
            let active = URL(fileURLWithPath: locations.store.path + suffix)
            if sourcePath == active.standardizedFileURL.resolvingSymlinksInPath().path { return true }
            if let a = try? active.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
               let b = try? source.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
               a.isEqual(b) {
                return true
            }
        }
        return false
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

    private func swapPairs(tag: String) -> [(from: URL, to: URL)] {
        ["", "-wal", "-shm"].map { suffix in
            (URL(fileURLWithPath: locations.store.path + suffix),
             URL(fileURLWithPath: locations.store.path + ".broken-\(tag)" + suffix))
        }
    }

    /// On failure the caller undoes the partial move through `swapPairs`.
    private func moveCurrentStoreAside(tag: String) throws -> [(from: URL, to: URL)] {
        var moved: [(from: URL, to: URL)] = []
        for pair in swapPairs(tag: tag) where fileManager.fileExists(atPath: pair.from.path) {
            try fileManager.moveItem(at: pair.from, to: pair.to)
            moved.append(pair)
        }
        return moved
    }

    /// Moves the files back; false when at least one of them could not be returned.
    @discardableResult
    private func rollbackMoves(_ moved: [(from: URL, to: URL)]) -> Bool {
        var ok = true
        for pair in moved.reversed() where fileManager.fileExists(atPath: pair.to.path) {
            do {
                try fileManager.moveItem(at: pair.to, to: pair.from)
            } catch {
                ok = false
            }
        }
        return ok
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

/// Exclusive lock for the data directory: `O_EXCL` file with the owner's pid. A lock of a dead process is taken over.
final class BootstrapLock {
    private let url: URL
    private let fileManager: FileManager

    private init(url: URL, fileManager: FileManager) {
        self.url = url
        self.fileManager = fileManager
    }

    static func take(at url: URL, fileManager: FileManager) -> BootstrapLock? {
        for _ in 0..<2 {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 {
                let pid = "\(getpid())\n"
                _ = pid.withCString { write(fd, $0, strlen($0)) }
                close(fd)
                return BootstrapLock(url: url, fileManager: fileManager)
            }
            guard errno == EEXIST else { return nil }
            // Held by a live process? Then it is theirs. Otherwise it was left by a crash and may be removed.
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               pid != getpid(), kill(pid, 0) == 0 || errno == EPERM {
                return nil
            }
            try? fileManager.removeItem(at: url)
        }
        return nil
    }

    func release() {
        try? fileManager.removeItem(at: url)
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
