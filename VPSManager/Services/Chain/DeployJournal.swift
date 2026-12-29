import Foundation

/// One chain deploy as the Mac remembers it. Rewritten on every journal change, so a deploy cut off by a crash or a
/// quit shows up on the next launch instead of disappearing. Holds server names, step titles and error text; the
/// deployer never puts `PROXY_URL` into any of them.
struct DeployOperation: Codable, Identifiable, Equatable, Sendable {
    struct PlannedNode: Codable, Equatable, Sendable {
        var nodeID: UUID
        var serverID: UUID
        var serverName: String
        var host: String
        var port: Int
    }

    enum Status: String, Codable, Sendable {
        case running
        case succeeded
        case failed
        /// The app stopped while the deploy was running, so what reached the servers is unknown.
        case interrupted
        /// A step may have reached a server, but its answer was lost or the journal could not be written afterwards.
        case unknown
    }

    enum StepState: String, Codable, Sendable {
        case running
        case done
        case skipped
        case failed
        /// The step started and its outcome was not recorded.
        case unknown
    }

    struct Step: Codable, Equatable, Sendable {
        var server: String
        var title: String
        var state: StepState
        var detail: String?
        /// rulesd operation id of this step, when the server returned one. Never a secret.
        var remoteOperationID: String? = nil
    }

    /// Operation id: unique per deploy, so a journal entry can be matched with the app's logs.
    let id: UUID
    let chainID: UUID
    let startedAt: Date
    var finishedAt: Date?
    var status: Status
    /// Servers in the order the deploy visits them (ingress first).
    var plannedServers: [String]
    /// Immutable node/server identity recorded at planning time. Empty in older journals.
    var plannedNodes: [PlannedNode] = []
    var steps: [Step]
    /// Filled on the next launch by comparing the journal with the servers. Absent until then.
    var reconcileNote: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, chainID, startedAt, finishedAt, status, plannedServers, plannedNodes, steps, reconcileNote
    }

    init(
        id: UUID,
        chainID: UUID,
        startedAt: Date,
        finishedAt: Date?,
        status: Status,
        plannedServers: [String],
        plannedNodes: [PlannedNode] = [],
        steps: [Step],
        reconcileNote: String? = nil
    ) {
        self.id = id
        self.chainID = chainID
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.status = status
        self.plannedServers = plannedServers
        self.plannedNodes = plannedNodes
        self.steps = steps
        self.reconcileNote = reconcileNote
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        chainID = try c.decode(UUID.self, forKey: .chainID)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        status = try c.decode(Status.self, forKey: .status)
        plannedServers = try c.decode([String].self, forKey: .plannedServers)
        plannedNodes = try c.decodeIfPresent([PlannedNode].self, forKey: .plannedNodes) ?? []
        steps = try c.decode([Step].self, forKey: .steps)
        reconcileNote = try c.decodeIfPresent(String.self, forKey: .reconcileNote)
    }
}

/// What the user does after a deploy that did not finish. Built from the journal alone, so it reads the same after
/// a restart. A deploy is reported as complete only when its status is `succeeded`.
enum RecoveryPlan {
    /// Title of the step that pushes rules to a node; a failure there can leave the route half-applied.
    static let applyStep = "Применить"

    static func text(for operation: DeployOperation) -> String? {
        switch operation.status {
        case .running, .succeeded:
            return nil
        case .interrupted:
            var text = "Установка прервалась: приложение закрылось до конца, состояние серверов неизвестно. "
                + "Повтор «Установить / обновить» продолжает только идемпотентные шаги. До повтора проверьте узлы в статусе цепочки."
            if let note = operation.reconcileNote, !note.isEmpty { text += " " + note }
            return text
        case .unknown:
            let at = operation.steps.last.map { " на шаге «\($0.title)» на \($0.server)" } ?? ""
            var text = "Установка остановлена\(at), успех не подтверждён: потерян ответ сервера или не записался журнал. "
                + "Не считайте установку завершённой. Сверьте узлы и повторите «Установить / обновить»."
            if let note = operation.reconcileNote, !note.isEmpty { text += " " + note }
            return text
        case .failed:
            return failedText(operation)
        }
    }

    private static func failedText(_ operation: DeployOperation) -> String {
        let stopped = operation.steps.last { $0.state == .failed }
        var parts: [String] = []
        if let stopped {
            parts.append("Остановились на шаге «\(stopped.title)» на \(stopped.server).")
        } else {
            parts.append("Остановились до первого шага узла.")
        }

        let finished = operation.plannedServers.filter { isFinished($0, in: operation) }
        if !finished.isEmpty {
            parts.append("Полностью обновлены: \(finished.joined(separator: ", ")).")
        }
        let pending = operation.plannedServers.filter { !finished.contains($0) && $0 != stopped?.server }
        if !pending.isEmpty {
            parts.append("Не обновлялись: \(pending.joined(separator: ", ")).")
        }

        if stopped?.title == applyStep {
            parts.append("Сбой при применении правил: rulesd откатывает свой apply, но связь между узлами могла уже измениться. Проверьте маршрут через статус цепочки.")
        }
        parts.append("Повтор «Установить / обновить» безопасен: все шаги идемпотентны.")
        return parts.joined(separator: " ")
    }

    /// A server is finished when it has steps and every one of them is done or skipped.
    private static func isFinished(_ server: String, in operation: DeployOperation) -> Bool {
        let mine = operation.steps.filter { $0.server == server }
        return !mine.isEmpty && mine.allSatisfy { $0.state == .done || $0.state == .skipped }
    }
}

/// An egress removed from the chain whose managed key could not be revoked yet. The server identity stays here
/// until cleanup succeeds, even though the node is no longer in the chain.
struct PendingCleanup: Codable, Equatable, Sendable, Identifiable {
    var id: String { linkName + "@" + host + ":" + String(port) }
    var linkName: String
    var host: String
    var port: Int
    var serverName: String
}

struct PendingCleanupStore {
    enum LoadState: Equatable, Sendable {
        case missing
        case loaded([PendingCleanup])
        case corrupt(String)
        case ioError(String)
    }

    let url: URL

    static var standard: PendingCleanupStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return PendingCleanupStore(url: support.appending(path: "VPSManager/pending-cleanup.json"))
    }

    func loadState() -> LoadState {
        do {
            let data = try Data(contentsOf: url)
            do {
                return .loaded(try JSONDecoder().decode([PendingCleanup].self, from: data))
            } catch {
                return .corrupt(describe(error))
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return .missing
        } catch {
            return .ioError(describe(error))
        }
    }

    func load() -> [PendingCleanup] {
        switch loadState() {
        case .loaded(let items): return items
        case .missing, .corrupt, .ioError: return []
        }
    }

    /// Durable: 0600 temporary file next to the target, fsync, rename, directory fsync. A failure after the
    /// rename is reported, because the old list is then already gone from disk.
    func save(_ items: [PendingCleanup]) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(items)
        let temporary = url.path(percentEncoded: false) + ".tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var closed = false
        defer { if !closed { close(fd) } }
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let n = write(fd, bytes.baseAddress! + written, bytes.count - written)
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written += n
            }
        }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
        closed = true
        guard rename(temporary, url.path(percentEncoded: false)) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            unlink(temporary)
            throw error
        }
        let dir = open(directory.path(percentEncoded: false), O_RDONLY)
        if dir >= 0 {
            _ = fsync(dir)
            close(dir)
        }
    }
}

/// What removing a link will touch. A key is revoked only when the egress lists that link name as authorized.
enum LinkRemoval {
    /// A link the chain needs: its key on `host` must not be revoked.
    struct Target: Equatable, Sendable {
        var linkName: String
        var host: String
        var port: Int
    }

    /// A link that stays and is proven alive. `alive == nil` (mihomo does not know the link yet) is not a proof.
    static func liveLink(_ links: [NodeStatus.Link], keeping wanted: Set<String>) -> String? {
        links.first { wanted.contains($0.name) && $0.alive == true }?.name
    }

    /// Drops records of links that are back in the chain on the same server under the same name.
    static func stillPending(_ items: [PendingCleanup], wanted: [Target]) -> [PendingCleanup] {
        items.filter { !wanted.contains(Target(linkName: $0.linkName, host: $0.host, port: $0.port)) }
    }

    static func ownsManagedKey(authorized: [String], linkName: String) -> Bool {
        authorized.contains(linkName)
    }
}

/// Keeps the most recent deploy journals as one JSON file each under Application Support.
struct OperationStore {
    struct LoadReport: Sendable {
        var operations: [DeployOperation]
        var unreadableFiles: [String]
        /// The directory itself could not be listed: the list of operations is incomplete, not empty.
        var listingError: String? = nil

        var isComplete: Bool { unreadableFiles.isEmpty && listingError == nil }
    }

    let directory: URL
    var keep = 20

    static var standard: OperationStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return OperationStore(directory: support.appending(path: "VPSManager/operations"))
    }

    func save(_ operation: DeployOperation) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path(percentEncoded: false))
        // Structured error text is redacted before it reaches disk. The live UI still shows the original message.
        var stored = operation
        stored.reconcileNote = stored.reconcileNote.map { SecretMasker.mask(text: $0) }
        stored.steps = stored.steps.map { step in
            var step = step
            step.detail = step.detail.map { SecretMasker.mask(text: $0) }
            return step
        }
        let url = fileURL(for: operation.id)
        let data = try Self.encoder.encode(stored)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    func loadReport() -> LoadReport {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path(percentEncoded: false)) else {
            return LoadReport(operations: [], unreadableFiles: [])
        }
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            return LoadReport(operations: [], unreadableFiles: [], listingError: describe(error))
        }
        var operations: [DeployOperation] = []
        var unreadable: [String] = []
        for url in files where url.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: url)
                operations.append(try Self.decoder.decode(DeployOperation.self, from: data))
            } catch {
                unreadable.append(url.lastPathComponent)
            }
        }
        operations.sort { $0.startedAt > $1.startedAt }
        return LoadReport(operations: operations, unreadableFiles: unreadable)
    }

    /// Newest first. Files that cannot be read are skipped: one damaged journal must not hide the others.
    func loadAll() -> [DeployOperation] {
        loadReport().operations
    }

    /// A deploy still marked `running` belongs to a previous app session that ended before it finished.
    /// A step that was still `running` has an unknown outcome.
    /// Returns the journals that could not be rewritten; they stay `running` on disk and are reported.
    @discardableResult
    func recoverInterrupted() -> [String] {
        let report = loadReport()
        guard report.isComplete else { return [] }
        var failed: [String] = []
        for var operation in report.operations where operation.status == .running {
            operation.status = .interrupted
            for index in operation.steps.indices where operation.steps[index].state == .running {
                operation.steps[index].state = .unknown
            }
            do {
                try save(operation)
            } catch {
                failed.append("\(operation.id.uuidString): \(describe(error))")
            }
        }
        return failed
    }

    func prune() {
        let report = loadReport()
        guard report.isComplete else { return }
        // An interrupted or unknown deploy is kept until it has been reconciled: its remote operations may still
        // need a human. Succeeded and failed ones, and reconciled interrupted ones, rotate.
        let rotating = report.operations.filter { op in
            switch op.status {
            case .succeeded, .failed: true
            case .interrupted, .unknown: op.reconcileNote != nil
            case .running: false
            }
        }
        for operation in rotating.dropFirst(keep) {
            try? FileManager.default.removeItem(at: fileURL(for: operation.id))
        }
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
