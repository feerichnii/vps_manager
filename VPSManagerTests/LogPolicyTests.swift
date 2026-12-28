import XCTest
@testable import VPSManager

final class LogPolicyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-logpolicy-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private static func fixed(_ settings: LogSettings) -> @Sendable () -> LogSettings { { settings } }

    private func server(id: UUID = UUID()) -> ServerConfig {
        ServerConfig(
            id: id, name: "S", host: "h", port: 22, username: "u", keyID: nil, hostKey: nil,
            monitoringEnabled: false, monitoringInterval: 10
        )
    }

    private func permissions(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func write(_ name: String, bytes: Int, age: TimeInterval, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 0x61, count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    // MARK: Permissions and backup

    func testDirectoriesAreOwnerOnlyAndExcludedFromBackup() throws {
        let store = LogStore(root: root, settings: { LogSettings() })
        let dir = store.directory(for: server())
        XCTAssertEqual(permissions(root), 0o700)
        XCTAssertEqual(permissions(dir), 0o700)
        let values = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testBackupExclusionCanBeTurnedOff() throws {
        var settings = LogSettings()
        settings.excludeFromBackup = false
        let store = LogStore(root: root, settings: Self.fixed(settings))
        _ = store.directory(for: server())
        let values = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertNotEqual(values.isExcludedFromBackup, true)
    }

    // MARK: Retention

    func testPruneRemovesFilesOlderThanRetention() throws {
        var settings = LogSettings()
        settings.retentionDays = 7
        settings.maxMegabytesPerServer = 0
        let store = LogStore(root: root, settings: Self.fixed(settings))
        let dir = store.directory(for: server())
        let old = try write("old.log", bytes: 10, age: 10 * 86_400, in: dir)
        let fresh = try write("fresh.log", bytes: 10, age: 3_600, in: dir)

        let result = store.prune()
        XCTAssertEqual(result.removedByAge, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testRetentionZeroKeepsEverything() throws {
        var settings = LogSettings()
        settings.retentionDays = 0
        settings.maxMegabytesPerServer = 0
        let store = LogStore(root: root, settings: Self.fixed(settings))
        let dir = store.directory(for: server())
        let ancient = try write("ancient.log", bytes: 10, age: 900 * 86_400, in: dir)
        XCTAssertEqual(store.prune().removedTotal, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ancient.path))
    }

    func testPruneEnforcesSizeCapOldestFirstAndSparesLiveFile() throws {
        var settings = LogSettings()
        settings.retentionDays = 0
        settings.maxMegabytesPerServer = 1
        let store = LogStore(root: root, settings: Self.fixed(settings))
        let dir = store.directory(for: server())
        let half = 400_000
        let oldest = try write("a.log", bytes: half, age: 3 * 3_600, in: dir)
        let middle = try write("b.log", bytes: half, age: 2 * 3_600, in: dir)
        let live = try write("c.log", bytes: half, age: 5, in: dir)   // written to just now

        let result = store.prune()
        XCTAssertEqual(result.removedBySize, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: middle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path), "a file in active use must survive")
    }

    func testPruneTightensPermissionsOfExistingFiles() throws {
        let store = LogStore(root: root, settings: { LogSettings() })
        let dir = store.directory(for: server())
        let file = try write("x.log", bytes: 4, age: 10, in: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        store.prune()
        XCTAssertEqual(permissions(file), 0o600)
        XCTAssertEqual(permissions(dir), 0o700)
    }

    // MARK: Switching logging off

    func testDisabledLoggingCreatesNoFilesForCommands() throws {
        var settings = LogSettings()
        settings.enabled = false
        let store = LogStore(root: root, settings: Self.fixed(settings))
        let url = CommandLogWriter.write(
            command: "echo hi", server: server(), startedAt: .now,
            outcome: .success(ExecResult(stdout: "hi\n", stderr: "", exitCode: 0, duration: 0.1, truncated: false)),
            store: store
        )
        XCTAssertNil(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "nothing may be created while logging is off")
    }

    func testPerServerOverrideDisablesOnlyThatServer() throws {
        let off = server()
        let on = server()
        var settings = LogSettings()
        settings.disabledServers = [off.id]
        let store = LogStore(root: root, settings: Self.fixed(settings))
        XCTAssertFalse(store.isLogging(for: off))
        XCTAssertTrue(store.isLogging(for: on))
    }

    func testPerServerOverrideRoundTripsThroughUserDefaults() throws {
        let suite = "vpsm-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        LogSettings.setLogging(false, for: id, in: defaults)
        XCTAssertEqual(LogSettings.load(from: defaults).disabledServers, [id])
        LogSettings.setLogging(true, for: id, in: defaults)
        XCTAssertTrue(LogSettings.load(from: defaults).disabledServers.isEmpty)
        XCTAssertEqual(LogSettings.load(from: defaults), LogSettings(), "defaults when nothing is stored")
    }

    // MARK: Session logger

    func testSessionLoggerMasksSecretsAndHonorsPause() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("s.log")
        let logger = SessionLogger(url: url, header: ["h"], maskSecrets: true)
        logger.write(output: Data("export TOKEN=abc123secret\r\nvisible line\r\n".utf8))
        logger.setPaused(true)
        logger.write(output: Data("hidden-while-paused\r\n".utf8))
        logger.setPaused(false)
        logger.write(output: Data("after resume\r\n".utf8))
        logger.close(reason: "test")

        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("abc123secret"))
        XCTAssertTrue(text.contains("TOKEN=\(SecretMasker.placeholder)"))
        XCTAssertTrue(text.contains("visible line"))
        XCTAssertFalse(text.contains("hidden-while-paused"))
        XCTAssertTrue(text.contains("after resume"))
        XCTAssertTrue(text.contains("приостановлено"))
    }

    func testSessionLoggerStopsAtSizeCap() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("cap.log")
        let logger = SessionLogger(url: url, header: [], maxBytes: 2_000)
        for _ in 0..<200 { logger.write(output: Data("line of some text to fill the log\r\n".utf8)) }
        logger.close(reason: "test")
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        XCTAssertLessThan(size, 2_500)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("лимит размера"))
    }

    // MARK: Masker

    func testMaskerCoversKnownFormats() {
        var masker = SecretMasker()
        let cases: [(String, String)] = [
            ("aws AKIAABCDEFGHIJKLMNOP end", "AKIAABCDEFGHIJKLMNOP"),
            ("token ghp_abcdefghijklmnopqrstuvwxyz0123456789", "ghp_abcdefghijklmnopqrstuvwxyz0123456789"),
            ("password=hunter2", "hunter2"),
            ("db_password: \"two words\"", "two words"),
            ("curl -H 'Authorization: Bearer eyJhbGciOi.payload.sig' x", "eyJhbGciOi.payload.sig"),
            ("mysql --password swordfish -u root", "swordfish"),
            ("curl https://alice:synthetic-pass@example.com/x", "synthetic-pass"),
        ]
        for (input, secret) in cases {
            let output = masker.mask(input)
            XCTAssertFalse(output.contains(secret), "\(input) -> \(output)")
            XCTAssertTrue(output.contains(SecretMasker.placeholder), output)
        }
    }

    func testMaskerHidesWholePrivateKeyBlockAndLeavesNormalTextAlone() {
        var masker = SecretMasker()
        XCTAssertEqual(masker.mask("ls -la /var/log"), "ls -la /var/log")
        XCTAssertEqual(masker.mask("Password:"), "Password:", "a bare prompt has nothing to hide")
        XCTAssertTrue(masker.mask("-----BEGIN OPENSSH PRIVATE KEY-----").contains(SecretMasker.placeholder))
        let body = masker.mask("b3BlbnNzaC1rZXktdjEAAAAABG5vbmU=")
        XCTAssertFalse(body.contains("b3BlbnNz"))
        XCTAssertTrue(masker.mask("-----END OPENSSH PRIVATE KEY-----").contains(SecretMasker.placeholder))
        XCTAssertEqual(masker.mask("normal again"), "normal again")
    }

    func testCommandLogMasksCommandAndOutput() throws {
        let store = LogStore(root: root, settings: { LogSettings() })
        let url = try XCTUnwrap(CommandLogWriter.write(
            command: "mysql --password=topsecret -e 'select 1'", server: server(), startedAt: .now,
            outcome: .success(ExecResult(stdout: "API_KEY=zzz999\n", stderr: "", exitCode: 0, duration: 0.2, truncated: false)),
            store: store
        ))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("topsecret"))
        XCTAssertFalse(text.contains("zzz999"))
        XCTAssertEqual(permissions(url), 0o600)
    }

    func testCommandLogRedactsStructuredErrorAndURLPassword() throws {
        struct Boom: LocalizedError {
            var errorDescription: String? { "failed https://bob:url-secret@example.com password=hidden-pass" }
        }
        let store = LogStore(root: root, settings: { LogSettings() })
        let url = try XCTUnwrap(CommandLogWriter.write(
            command: "true", server: server(), startedAt: .now, outcome: .failure(Boom()), store: store
        ))
        // Reading the file is the same text the log screen and a manual copy would show.
        let exported = store.read(url)
        XCTAssertFalse(exported.contains("url-secret"))
        XCTAssertFalse(exported.contains("hidden-pass"))
        XCTAssertTrue(exported.contains(SecretMasker.placeholder))
    }

    func testDisabledProbeMakesNoDecisionToContactTheEndpoint() async throws {
        TrafficProbe.enabledOverride = false
        defer { TrafficProbe.enabledOverride = nil }
        XCTAssertFalse(TrafficProbe.isEnabled)
        // Port 1 would fail if a request were sent. nil means the probe was skipped.
        let result = try await TrafficProbe.runIfEnabled(socksPort: 1, timeout: 1)
        XCTAssertNil(result)
    }

    func testJournalOnDiskRedactsStepDetail() throws {
        let dir = root.appendingPathComponent("operations")
        let store = OperationStore(directory: dir)
        let operation = DeployOperation(
            id: UUID(), chainID: UUID(), startedAt: .now, finishedAt: .now, status: .failed,
            plannedServers: ["edge"],
            steps: [DeployOperation.Step(
                server: "edge", title: "Применить", state: .failed,
                detail: "rulesd: password=journal-secret https://u:journal-url@host", remoteOperationID: nil
            )]
        )
        try store.save(operation)
        let text = try String(contentsOf: dir.appendingPathComponent("\(operation.id.uuidString).json"), encoding: .utf8)
        XCTAssertFalse(text.contains("journal-secret"))
        XCTAssertFalse(text.contains("journal-url"))
        let mode = (try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o700)
    }
}

final class BundledLegalTextsTests: XCTestCase {
    func testLicenseAndNoticesAreBundledAndCoverTheStack() throws {
        let license = try XCTUnwrap(AppInfo.resourceText("LICENSE", extension: nil), "LICENSE must be in the app bundle")
        XCTAssertTrue(license.hasPrefix("MIT License"))
        let notices = try XCTUnwrap(AppInfo.resourceText("THIRD_PARTY_NOTICES", extension: "md"))
        for name in ["Citadel", "swift-nio-ssh", "swift-nio", "swift-crypto", "SwiftTerm", "BigInt"] {
            XCTAssertTrue(notices.contains(name), "\(name) missing from third-party notices")
        }
    }

    func testKeychainServiceKeepsItsValue() {
        XCTAssertEqual(KeychainStore.shared.service, "com.feerichnii.VPSManager")
    }
}
