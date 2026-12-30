import XCTest
@testable import VPSManager

/// A throw-away "server" directory: fake `sshd`, `sudo`, `systemctl` in a bin dir and a temp sshd_config tree.
/// The real hardening script runs against it, so the shell logic is tested without touching /etc/ssh.
final class FakeSSHHost {
    let root: URL
    let bin: URL
    let config: URL
    let dropIns: URL
    let state: URL
    let systemd: URL
    let log: URL

    /// What the script sees as `$SSH_CONNECTION` when run directly (client ip/port, server ip/port).
    static let connection = "203.0.113.5 50022 198.51.100.7 22"

    var paths: PasswordAuthHardening.Paths {
        .init(config: config.path, dropInDirectory: dropIns.path, stateDirectory: state.path, systemdDirectory: systemd.path)
    }

    var recoveryUnit: URL { systemd.appendingPathComponent(PasswordAuthHardening.recoveryUnit) }
    var bootID: URL { root.appendingPathComponent("boot_id") }
    var recoverScript: URL { state.appendingPathComponent("recover.sh") }

    init(config text: (FakeSSHHost) -> String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-fakehost-\(UUID().uuidString)")
        bin = root.appendingPathComponent("bin")
        config = root.appendingPathComponent("sshd_config")
        dropIns = root.appendingPathComponent("sshd_config.d")
        state = root.appendingPathComponent("state")
        systemd = root.appendingPathComponent("systemd")
        log = root.appendingPathComponent("calls.log")
        let fm = FileManager.default
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: dropIns, withIntermediateDirectories: true)
        try fm.createDirectory(at: systemd, withIntermediateDirectories: true)
        try "boot-1\n".write(to: bootID, atomically: true, encoding: .utf8)
        try "".write(to: log, atomically: true, encoding: .utf8)
        try install("sudo", """
        #!/bin/sh
        [ "$1" = "-n" ] && shift
        if [ "$FAKE_NO_SUDO" = "1" ]; then exit 1; fi
        exec "$@"
        """)
        try install("systemctl", """
        #!/bin/sh
        echo "systemctl $*" >> "$FAKE_LOG"
        case "$1" in
          reload) [ "$FAKE_RELOAD_FAIL" = "1" ] && exit 1 ;;
          enable) [ "$FAKE_SYSTEMCTL_ENABLE_FAIL" = "1" ] && { echo "Failed to enable unit" >&2; exit 1; } ;;
        esac
        exit 0
        """)
        try install("service", """
        #!/bin/sh
        echo "service $*" >> "$FAKE_LOG"
        exit 1
        """)
        // Both watchdog launchers run the timer detached, like the real ones.
        try install("systemd-run", """
        #!/bin/sh
        echo "systemd-run $*" >> "$FAKE_LOG"
        [ "$FAKE_SYSTEMD_RUN_FAIL" = "1" ] && exit 1
        while [ $# -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done
        [ "$FAKE_SYSTEMD_RUN_NO_START" = "1" ] && exit 0
        nohup "$@" </dev/null >/dev/null 2>&1 &
        exit 0
        """)
        try install("setsid", """
        #!/bin/sh
        echo "setsid $*" >> "$FAKE_LOG"
        exec "$@"
        """)
        try install("sshd", Self.fakeSSHD)
        try text(self).write(to: config, atomically: true, encoding: .utf8)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func removeTool(_ name: String) throws {
        try FileManager.default.removeItem(at: bin.appendingPathComponent(name))
    }

    private func install(_ name: String, _ body: String) throws {
        let url = bin.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Environment that makes the fake tools active (also usable as sshd `SetEnv`).
    func environment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = [
            "PATH": "\(bin.path):/usr/bin:/bin",
            "FAKE_SSHD_CONFIG": config.path,
            "FAKE_LOG": log.path,
            "VPSMANAGER_BOOT_ID_FILE": bootID.path,
        ]
        env.merge(extra) { $1 }
        return env
    }

    var configText: String { (try? String(contentsOf: config, encoding: .utf8)) ?? "" }
    var calls: String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
    var backups: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("sshd_config.vpsmanager-") }.sorted()
    }
    var dropIn: URL { dropIns.appendingPathComponent("00-vpsmanager.conf") }
    var lockExists: Bool { FileManager.default.fileExists(atPath: state.appendingPathComponent(".lock").path) }

    func operation(_ id: String) -> URL { state.appendingPathComponent(id) }

    func marker(_ name: String, of id: String) -> Bool {
        FileManager.default.fileExists(atPath: operation(id).appendingPathComponent(name).path)
    }

    /// Runs a script body like `sh -c` on the server would.
    func run(_ script: String, env: [String: String] = [:]) throws -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = environment(["SSH_CONNECTION": Self.connection].merging(env) { $1 })
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    /// Minimal model of `sshd -t` / `sshd -T [-C user=…]`: Include expansion, first value wins, Match User/all overrides.
    static let fakeSSHD = #"""
    #!/bin/sh
    echo "sshd $*" >> "$FAKE_LOG"
    case "$1" in
      -t)
        [ "$FAKE_SSHD_T_FAIL" = "1" ] && { echo "line 1: Bad configuration option" >&2; exit 1; }
        exit 0 ;;
    esac
    USER_NAME=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -C) USER_NAME="$(printf '%s' "$2" | tr ',' '\n' | sed -n 's/^user=//p')"; shift ;;
      esac
      shift
    done
    emit() {
      while IFS= read -r line; do
        set -- $line
        key="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
        case "$key" in
          include) for f in $2; do [ -f "$f" ] && emit "$f"; done ;;
          *) printf '%s\n' "$line" ;;
        esac
      done < "$1"
    }
    emit "$FAKE_SSHD_CONFIG" | awk -v user="$USER_NAME" -v knows="$FAKE_KNOWS_CHALLENGE" '
      BEGIN { inmatch = 0; ok = 0 }
      { k = tolower($1) }
      k == "" || substr($1, 1, 1) == "#" { next }
      k == "match" {
        inmatch = 1; ok = 0
        if (tolower($2) == "all") ok = 1
        else if (tolower($2) == "user" && $3 == user) ok = 1
        next
      }
      { if (k == "challengeresponseauthentication") k = "kbdinteractiveauthentication" }
      inmatch { if (ok) over[k] = tolower($2); next }
      { if (!(k in glob)) glob[k] = tolower($2) }
      function get(name, dflt) { return (name in over) ? over[name] : ((name in glob) ? glob[name] : dflt) }
      END {
        print "passwordauthentication " get("passwordauthentication", "yes")
        print "kbdinteractiveauthentication " get("kbdinteractiveauthentication", "yes")
        print "permitrootlogin " get("permitrootlogin", "prohibit-password")
        if (knows == "1") print "challengeresponseauthentication " get("kbdinteractiveauthentication", "yes")
      }'
    """#
}

final class HardeningScriptTests: XCTestCase {
    private func standardHost(extra: String = "") throws -> FakeSSHHost {
        try FakeSSHHost { _ in "Port 22\nPasswordAuthentication yes\nUsePAM yes\n\(extra)" }
    }

    private func dropInHost(passwordLine: String = "", matchBlock: String = "") throws -> FakeSSHHost {
        let host = try FakeSSHHost { host in
            "\(passwordLine)Include \(host.dropIns.path)/*.conf\nUsePAM yes\n\(matchBlock)"
        }
        try "PasswordAuthentication yes\nKbdInteractiveAuthentication yes\n"
            .write(to: host.dropIns.appendingPathComponent("50-cloud-init.conf"), atomically: true, encoding: .utf8)
        return host
    }

    private func script(
        _ host: FakeSSHHost, root: Bool = false, watchdog: Int = 120, id: String = UUID().uuidString.lowercased()
    ) -> String {
        PasswordAuthHardening.scriptBody(
            options: .init(prohibitRootPassword: root, watchdogSeconds: watchdog), paths: host.paths, operationID: id
        )
    }

    /// Body of a `sh -c '…'` command line produced by commit/restore.
    private func body(_ wrapped: String?) throws -> String {
        let line = try XCTUnwrap(wrapped)
        XCTAssertTrue(line.hasPrefix("sh -c '"))
        return String(line.dropFirst("sh -c '".count).dropLast()).replacingOccurrences(of: "'\\''", with: "'")
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
    }

    private static let block = "# vpsmanager-hardening begin\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n"

    func testMainConfigModePrependsDirectivesAndKeepsOriginalInBackup() throws {
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(host.configText.hasPrefix(Self.block), host.configText)
        XCTAssertFalse(host.configText.contains("ChallengeResponseAuthentication"), "unknown to this sshd, so not written")
        XCTAssertEqual(host.backups.count, 1)
        let backup = try String(contentsOf: host.root.appendingPathComponent(host.backups[0]), encoding: .utf8)
        XCTAssertEqual(backup, original)
        let report = PasswordAuthHardening.parseReport(result.out)
        XCTAssertEqual(report.mode, "main")
        XCTAssertTrue(report.summary.contains("passwordauthentication=no"))
        XCTAssertTrue(host.calls.contains("systemctl reload ssh"))
    }

    func testChallengeResponseIsWrittenOnlyWhenSshdStillKnowsIt() throws {
        let host = try standardHost()
        let result = try host.run(script(host), env: ["FAKE_KNOWS_CHALLENGE": "1"])
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(host.configText.contains("ChallengeResponseAuthentication no"))
    }

    func testDropInWinsOverCloudInitFile() throws {
        let host = try dropInHost()
        let main = host.configText
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertEqual(host.configText, main, "the main file stays untouched in drop-in mode")
        XCTAssertTrue(try String(contentsOf: host.dropIn, encoding: .utf8).contains("PasswordAuthentication no"))
        XCTAssertEqual(PasswordAuthHardening.parseReport(result.out).mode, "dropin")
    }

    func testDropInOverriddenByEarlierMainFileValueIsRolledBack() throws {
        let host = try dropInHost(passwordLine: "PasswordAuthentication yes\n")
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 23, result.err)
        XCTAssertTrue(result.err.contains("passwordauthentication=yes"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.dropIn.path), "the drop-in must be removed again")
        XCTAssertFalse(host.calls.contains("systemctl reload"), "nothing was applied, so sshd must not be reloaded")
    }

    func testMatchBlockOverrideIsDetectedAndRolledBack() throws {
        let host = try dropInHost(matchBlock: "Match User \(NSUserName())\n    PasswordAuthentication yes\n")
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 23, result.err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.dropIn.path))
    }

    func testMatchBlockForOtherUsersDoesNotBlock() throws {
        let host = try dropInHost(matchBlock: "Match User somebody-else\n    PasswordAuthentication yes\n")
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 0, result.err)
        let report = PasswordAuthHardening.parseReport(result.out)
        XCTAssertEqual(report.matchWarning, "Match User somebody-else => passwordauthentication=yes", result.out)
        XCTAssertNotNil(report.operationID)
    }

    func testKbdInteractiveStillEnabledFailsTheCheck() throws {
        // PAM prompts for passwords through keyboard-interactive; only "no" on both closes that door.
        let host = try dropInHost(matchBlock: "Match User \(NSUserName())\n    KbdInteractiveAuthentication yes\n")
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 23, result.err)
        XCTAssertTrue(result.err.contains("kbdinteractiveauthentication=yes"))
    }

    func testInvalidConfigRestoresMainFile() throws {
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host), env: ["FAKE_SSHD_T_FAIL": "1"])
        XCTAssertEqual(result.status, 21)
        XCTAssertEqual(host.configText, original)
    }

    func testReloadFailureRestoresAndReloadsAgain() throws {
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host), env: ["FAKE_RELOAD_FAIL": "1"])
        XCTAssertEqual(result.status, 22)
        XCTAssertEqual(host.configText, original)
    }

    func testNeedsPrivilegesWithoutSudo() throws {
        try XCTSkipIf(getuid() == 0, "running as root")
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host), env: ["FAKE_NO_SUDO": "1"])
        XCTAssertEqual(result.status, 20)
        XCTAssertEqual(host.configText, original)
        XCTAssertTrue(host.backups.isEmpty, "no backup is made before privileges are confirmed")
    }

    func testOnlyThreeNewestBackupsAreKept() throws {
        let host = try standardHost()
        for stamp in ["20200101000000", "20200102000000", "20200103000000", "20200104000000", "20200105000000"] {
            try "old".write(
                to: host.root.appendingPathComponent("sshd_config.vpsmanager-\(stamp).bak"),
                atomically: true, encoding: .utf8
            )
        }
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertEqual(host.backups.count, PasswordAuthHardening.backupsToKeep)
        XCTAssertFalse(host.backups.contains("sshd_config.vpsmanager-20200101000000.bak"))
        XCTAssertTrue(host.backups.contains("sshd_config.vpsmanager-20200105000000.bak"))
        XCTAssertTrue(host.backups.contains { !$0.contains("2020") }, "the fresh backup must survive")
    }

    func testPermitRootLoginOptionIsOptional() throws {
        let off = try standardHost()
        XCTAssertEqual(try off.run(script(off)).status, 0)
        XCTAssertFalse(off.configText.contains("PermitRootLogin"))

        let on = try standardHost()
        let result = try on.run(script(on, root: true))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(on.configText.contains("PermitRootLogin prohibit-password"))
        XCTAssertTrue(result.out.contains("permitrootlogin=prohibit-password"))
    }

    func testPermitRootLoginOverriddenByMatchIsRolledBack() throws {
        let host = try dropInHost(matchBlock: "Match User \(NSUserName())\n    PermitRootLogin yes\n")
        let result = try host.run(script(host, root: true))
        XCTAssertEqual(result.status, 23, result.err)
        XCTAssertTrue(result.err.contains("permitrootlogin=yes"))
    }

    func testRestoreAndCommitRejectAnythingButAnOperationID() {
        let paths = PasswordAuthHardening.Paths()
        for bad in [
            "/etc/passwd", "../../etc", "x; rm -rf /", "", "6F9619FF-8B86-D011-B42D-00C04FC964FF",
            "6f9619ff-8b86-d011-b42d-00c04fc964ff; rm -rf /", "6f9619ff8b86d011b42d00c04fc964ff",
        ] {
            XCTAssertNil(PasswordAuthHardening.restoreScript(operationID: bad, paths: paths), bad)
            XCTAssertNil(PasswordAuthHardening.commitScript(operationID: bad, paths: paths), bad)
        }
        let good = "6f9619ff-8b86-d011-b42d-00c04fc964ff"
        XCTAssertNotNil(PasswordAuthHardening.restoreScript(operationID: good, paths: paths))
        XCTAssertNotNil(PasswordAuthHardening.commitScript(operationID: good, paths: paths))
    }

    // MARK: - Exact rollback, lock, watchdog (T01)

    func testReportCarriesOperationIDAndLockIsHeldUntilCommit() throws {
        let host = try standardHost()
        let id = UUID().uuidString.lowercased()
        let result = try host.run(script(host, id: id))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertEqual(PasswordAuthHardening.parseReport(result.out).operationID, id)
        XCTAssertTrue(host.lockExists, "the operation stays locked until it is committed or restored")
        XCTAssertTrue(host.marker("sshd_config", of: id))
        XCTAssertTrue(host.marker("dropin.absent", of: id))

        let commit = try host.run(body(PasswordAuthHardening.commitScript(operationID: id, paths: host.paths)))
        XCTAssertEqual(commit.status, 0, commit.err)
        XCTAssertTrue(host.marker("committed", of: id))
        XCTAssertFalse(host.lockExists)
    }

    func testRepeatedHardeningIsIdempotent() throws {
        let host = try standardHost()
        let first = UUID().uuidString.lowercased()
        XCTAssertEqual(try host.run(script(host, id: first)).status, 0)
        _ = try host.run(body(PasswordAuthHardening.commitScript(operationID: first, paths: host.paths)))
        let afterFirst = host.configText

        let second = UUID().uuidString.lowercased()
        let result = try host.run(script(host, id: second))
        XCTAssertEqual(result.status, 0, result.err)
        _ = try host.run(body(PasswordAuthHardening.commitScript(operationID: second, paths: host.paths)))
        XCTAssertEqual(host.configText, afterFirst, "a second run must not stack another block")
        XCTAssertEqual(host.configText.components(separatedBy: "PasswordAuthentication no").count, 2)
    }

    func testRestoreByOperationKeepsExistingDropInBytesAndMode() throws {
        let host = try dropInHost()
        let previous = "# managed by hand\nPasswordAuthentication yes\nMaxAuthTries 3\n"
        try previous.write(to: host.dropIn, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: host.dropIn.path)
        let main = host.configText
        let id = UUID().uuidString.lowercased()

        let result = try host.run(script(host, id: id))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertEqual(PasswordAuthHardening.parseReport(result.out).mode, "dropin")
        XCTAssertNotEqual(try String(contentsOf: host.dropIn, encoding: .utf8), previous)

        let restore = try host.run(body(PasswordAuthHardening.restoreScript(operationID: id, paths: host.paths)))
        XCTAssertEqual(restore.status, 0, restore.err)
        XCTAssertEqual(try String(contentsOf: host.dropIn, encoding: .utf8), previous, "the old drop-in must come back, not vanish")
        let mode = try FileManager.default.attributesOfItem(atPath: host.dropIn.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(host.configText, main)
        XCTAssertTrue(host.marker("restored", of: id))
        XCTAssertFalse(host.lockExists)
        XCTAssertTrue(host.calls.contains("systemctl reload ssh"))
    }

    func testFailedCheckRestoresExistingDropInInsteadOfDeletingIt() throws {
        let host = try dropInHost(passwordLine: "PasswordAuthentication yes\n")
        let previous = "MaxAuthTries 3\n"
        try previous.write(to: host.dropIn, atomically: true, encoding: .utf8)
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 23, result.err)
        XCTAssertEqual(try String(contentsOf: host.dropIn, encoding: .utf8), previous)
        XCTAssertFalse(host.lockExists)
    }

    func testStricterPermitRootLoginIsNotWeakened() throws {
        for strict in ["no", "forced-commands-only"] {
            let host = try standardHost(extra: "PermitRootLogin \(strict)\n")
            let result = try host.run(script(host, root: true))
            XCTAssertEqual(result.status, 0, result.err)
            XCTAssertFalse(host.configText.contains("PermitRootLogin prohibit-password"), strict)
            XCTAssertTrue(result.out.contains("permitrootlogin=\(strict)"), result.out)
        }
    }

    func testReloadFailureRestoresBothFiles() throws {
        let host = try dropInHost()
        let previous = "MaxAuthTries 3\n"
        try previous.write(to: host.dropIn, atomically: true, encoding: .utf8)
        let main = host.configText
        let id = UUID().uuidString.lowercased()
        let result = try host.run(script(host, id: id), env: ["FAKE_RELOAD_FAIL": "1"])
        XCTAssertEqual(result.status, 22, result.err)
        XCTAssertEqual(host.configText, main)
        XCTAssertEqual(try String(contentsOf: host.dropIn, encoding: .utf8), previous)
        XCTAssertTrue(host.marker("restored", of: id))
        XCTAssertFalse(host.lockExists)
    }

    func testWatchdogRestoresWhenTheOperationIsNeverCommitted() throws {
        let host = try standardHost()
        let original = host.configText
        let id = UUID().uuidString.lowercased()
        let result = try host.run(script(host, watchdog: 1, id: id))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertNotEqual(host.configText, original)

        // The SSH session is gone: nobody commits. The detached timer must bring the old file back.
        // The watchdog marks "restored" and only then releases the lock.
        waitUntil { host.marker("restored", of: id) && !host.lockExists }
        XCTAssertTrue(host.marker("restored", of: id))
        XCTAssertEqual(host.configText, original)
        XCTAssertFalse(host.lockExists)
        XCTAssertEqual(host.calls.components(separatedBy: "systemctl reload ssh").count, 3, "reload after apply and after restore")

        // A late commit learns that the timer already rolled back.
        let commit = try host.run(body(PasswordAuthHardening.commitScript(operationID: id, paths: host.paths)))
        XCTAssertEqual(commit.status, 27, commit.err)
    }

    func testCommitCancelsTheWatchdog() throws {
        let host = try standardHost()
        let id = UUID().uuidString.lowercased()
        XCTAssertEqual(try host.run(script(host, watchdog: 1, id: id)).status, 0)
        let hardened = host.configText
        let commit = try host.run(body(PasswordAuthHardening.commitScript(operationID: id, paths: host.paths)))
        XCTAssertEqual(commit.status, 0, commit.err)

        Thread.sleep(forTimeInterval: 2.5)
        XCTAssertEqual(host.configText, hardened)
        XCTAssertFalse(host.marker("restored", of: id))
        XCTAssertTrue(host.marker("committed", of: id))
    }

    func testParallelRunGetsBusyAndChangesNothing() throws {
        let host = try standardHost()
        let first = UUID().uuidString.lowercased()
        XCTAssertEqual(try host.run(script(host, id: first)).status, 0)
        let hardened = host.configText

        let second = try host.run(script(host))
        XCTAssertEqual(second.status, 24, second.err)
        XCTAssertTrue(second.err.contains("BUSY op=\(first)"), second.err)
        XCTAssertEqual(host.configText, hardened)
        XCTAssertTrue(host.lockExists, "the other operation's lock must stay")

        _ = try host.run(body(PasswordAuthHardening.commitScript(operationID: first, paths: host.paths)))
        XCTAssertEqual(try host.run(script(host)).status, 0, "free again after commit")
    }

    func testEarlierRootRestrictionSurvivesARunWithoutThatOption() throws {
        for host in [try standardHost(extra: "PermitRootLogin yes\n"), try dropInHost(matchBlock: "PermitRootLogin yes\n")] {
            let first = UUID().uuidString.lowercased()
            XCTAssertEqual(try host.run(script(host, root: true, id: first)).status, 0)
            _ = try host.run(body(PasswordAuthHardening.commitScript(operationID: first, paths: host.paths)))

            let second = try host.run(script(host, root: false))
            XCTAssertEqual(second.status, 0, second.err)
            XCTAssertTrue(second.out.contains("permitrootlogin=prohibit-password"), second.out)
        }
    }

    /// A lock left by a run that died before its rollback timer: free after a while, never while it is fresh.
    func testAbandonedLockIsTakenOverOnlyWhenOld() throws {
        let host = try standardHost()
        let dead = UUID().uuidString.lowercased()
        let lock = host.state.appendingPathComponent(".lock")
        let fm = FileManager.default
        try fm.createDirectory(at: lock, withIntermediateDirectories: true)
        try fm.createDirectory(at: host.operation(dead), withIntermediateDirectories: true)
        try "\(dead)\n".write(to: lock.appendingPathComponent("op"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try host.run(script(host)).status, 24)

        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: lock.path)
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(host.marker("abandoned", of: dead))
    }

    func testLockOfAnOperationThatNeedsRecoveryIsNeverTakenOver() throws {
        let host = try standardHost()
        let broken = UUID().uuidString.lowercased()
        let lock = host.state.appendingPathComponent(".lock")
        let fm = FileManager.default
        try fm.createDirectory(at: lock, withIntermediateDirectories: true)
        try fm.createDirectory(at: host.operation(broken).appendingPathComponent("decided"), withIntermediateDirectories: true)
        try "".write(to: host.operation(broken).appendingPathComponent("recovery_required"), atomically: true, encoding: .utf8)
        try "\(broken)\n".write(to: lock.appendingPathComponent("op"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: lock.path)
        let original = host.configText
        XCTAssertEqual(try host.run(script(host)).status, 24)
        XCTAssertEqual(host.configText, original)
        XCTAssertTrue(host.lockExists)
    }

    /// The boot-time recovery unit is written and enabled before the first change; the report says so.
    func testRecoveryUnitIsInstalledBeforeMutation() throws {
        let host = try standardHost()
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 0, result.err)
        let unit = try String(contentsOf: host.recoveryUnit, encoding: .utf8)
        XCTAssertTrue(unit.contains("Before=ssh.service sshd.service ssh.socket sshd.socket"), unit)
        XCTAssertTrue(unit.contains("ExecStart=/bin/sh \(host.state.path)/recover.sh"), unit)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: host.recoverScript.path))
        XCTAssertTrue(host.calls.contains("systemctl daemon-reload"))
        XCTAssertTrue(host.calls.contains("systemctl enable --quiet \(PasswordAuthHardening.recoveryUnit)"))
        XCTAssertEqual(PasswordAuthHardening.parseReport(result.out).recovery, "unit")
        let calls = host.calls
        XCTAssertLessThan(try XCTUnwrap(calls.range(of: "systemctl enable")).lowerBound,
                          try XCTUnwrap(calls.range(of: "systemctl reload")).lowerBound, "the unit is in place before sshd is touched")
    }

    /// systemd refuses the unit: nothing is changed.
    func testRecoveryUnitFailureChangesNothing() throws {
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host), env: ["FAKE_SYSTEMCTL_ENABLE_FAIL": "1"])
        XCTAssertEqual(result.status, 28, result.err)
        XCTAssertEqual(host.configText, original)
        XCTAssertFalse(host.calls.contains("systemctl reload"))
        XCTAssertFalse(host.lockExists)
    }

    /// After a reboot the unit returns the snapshot of an undecided operation and leaves decided ones alone.
    func testRecoverScriptRestoresOperationsCutOffByReboot() throws {
        let host = try standardHost()
        let original = host.configText
        let cut = UUID().uuidString.lowercased()
        XCTAssertEqual(try host.run(script(host, id: cut)).status, 0) // not committed: the "reboot" happens now
        XCTAssertNotEqual(host.configText, original)
        try "boot-2\n".write(to: host.bootID, atomically: true, encoding: .utf8) // the reboot

        let fresh = UUID().uuidString.lowercased()
        let broken = UUID().uuidString.lowercased()
        let fm = FileManager.default
        // An operation of this very boot (still running) and one that already needs a human: both untouched.
        try fm.createDirectory(at: host.operation(fresh), withIntermediateDirectories: true)
        try "boot-2\n".write(to: host.operation(fresh).appendingPathComponent("boot"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: host.operation(broken).appendingPathComponent("decided"), withIntermediateDirectories: true)
        try "".write(to: host.operation(broken).appendingPathComponent("recovery_required"), atomically: true, encoding: .utf8)

        let recover = try host.run(try String(contentsOf: host.recoverScript, encoding: .utf8))
        XCTAssertEqual(recover.status, 0, recover.err)
        XCTAssertEqual(host.configText, original, "the snapshot is back before sshd starts")
        XCTAssertTrue(host.marker("restored_at_boot", of: cut))
        XCTAssertFalse(host.lockExists)
        XCTAssertFalse(host.marker("decided", of: fresh))
        XCTAssertTrue(host.marker("recovery_required", of: broken))
        XCTAssertFalse(host.marker("restored", of: broken))
    }

    func testNoWatchdogMeansNoChange() throws {
        let host = try standardHost()
        try host.removeTool("systemd-run")
        try host.removeTool("setsid")
        let original = host.configText
        let result = try host.run(script(host))
        XCTAssertEqual(result.status, 25, result.err)
        XCTAssertEqual(host.configText, original)
        XCTAssertTrue(host.backups.isEmpty)
        XCTAssertFalse(host.lockExists)
    }

    func testWatchdogPrefersSystemdRunAndFallsBackToSetsid() throws {
        let systemd = try standardHost()
        let id = UUID().uuidString.lowercased()
        XCTAssertEqual(try systemd.run(script(systemd, id: id)).status, 0)
        XCTAssertTrue(systemd.calls.contains("systemd-run --unit=vpsmanager-hardening-\(id)"), systemd.calls)
        XCTAssertFalse(systemd.calls.contains("setsid "))

        let fallback = try standardHost()
        let result = try fallback.run(script(fallback), env: ["FAKE_SYSTEMD_RUN_FAIL": "1"])
        XCTAssertEqual(result.status, 0, result.err)
        waitUntil { fallback.calls.contains("setsid nohup /bin/sh") }
        XCTAssertTrue(fallback.calls.contains("setsid nohup /bin/sh"), fallback.calls)
        XCTAssertTrue(result.out.contains("watchdog=setsid"))
    }

    func testWatchdogMustStartBeforeConfigMutation() throws {
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host), env: ["FAKE_SYSTEMD_RUN_NO_START": "1"])
        XCTAssertEqual(result.status, 25, result.err)
        XCTAssertTrue(result.err.contains("NO_WATCHDOG_START"), result.err)
        XCTAssertEqual(host.configText, original)
        XCTAssertFalse(host.lockExists)
    }

    func testEffectiveConfigIsEvaluatedForTheRealConnection() throws {
        let host = try standardHost()
        XCTAssertEqual(try host.run(script(host)).status, 0)
        XCTAssertTrue(
            host.calls.contains("-T -C user=\(NSUserName()),host=203.0.113.5,addr=203.0.113.5,laddr=198.51.100.7,lport=22"),
            host.calls
        )
    }

    func testUnknownConnectionIsAnErrorNotAFallback() throws {
        let host = try standardHost()
        let original = host.configText
        let result = try host.run(script(host), env: ["SSH_CONNECTION": ""])
        XCTAssertEqual(result.status, 23, result.err)
        XCTAssertTrue(result.err.contains("connection=unknown"))
        XCTAssertEqual(host.configText, original)
        XCTAssertFalse(host.lockExists)
    }

    func testRestoreOfUnknownOperationRequiresRecovery() throws {
        let host = try standardHost()
        let restore = try host.run(body(PasswordAuthHardening.restoreScript(
            operationID: UUID().uuidString.lowercased(), paths: host.paths
        )))
        XCTAssertEqual(restore.status, 26, restore.err)
    }
}

/// End to end through a real SSH session: probe connection, rollback via the original connection.
final class HardeningFlowTests: XCTestCase {
    private func makePool(keys: @escaping @Sendable (Int) -> String) -> SSHConnectionPool {
        let calls = Box<Int>(0)
        return SSHConnectionPool(
            keyProvider: { _ in
                calls.value += 1
                return KeyMaterial(pem: keys(calls.value))
            },
            prompter: nil
        )
    }

    private func server(port: Int, hostKey: String) -> ServerConfig {
        ServerConfig(
            id: UUID(), name: "local", host: "127.0.0.1", port: port, username: NSUserName(),
            keyID: UUID(), hostKey: hostKey, monitoringEnabled: false, monitoringInterval: 10
        )
    }

    /// A valid OpenSSH key that the test server does not authorize.
    private static func freshPrivateKey() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-stranger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", dir.appendingPathComponent("k").path]
        try keygen.run()
        keygen.waitUntilExit()
        return try String(contentsOf: dir.appendingPathComponent("k"), encoding: .utf8)
    }

    private func sshd(for host: FakeSSHHost) throws -> LocalSSHD {
        let setEnv = host.environment().map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        return try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line], extraConfig: "SetEnv \(setEnv)")
    }

    func testSuccessfulHardeningKeepsConfigAndReportsBackup() async throws {
        let host = try FakeSSHHost { _ in "PasswordAuthentication yes\n" }
        let sshd = try sshd(for: host)
        defer { sshd.stop() }
        let pool = makePool { _ in TestKeys.ed25519PEM }
        let server = server(port: sshd.port, hostKey: try sshd.hostKeyLine)

        let report = try await PasswordAuthHardening.disable(on: server, using: pool, paths: host.paths)
        XCTAssertTrue(report.hasPrefix("Вход по паролю отключён"), report)
        XCTAssertTrue(report.contains("sshd_config.vpsmanager-"), report)
        XCTAssertTrue(host.configText.hasPrefix("# vpsmanager-hardening begin\nPasswordAuthentication no"))
        let id = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: host.state.path).first { UUID(uuidString: $0) != nil })
        XCTAssertTrue(host.marker("committed", of: id), "a verified operation is committed")
        XCTAssertFalse(host.lockExists)
        await pool.disconnectAll()
    }

    func testFailedProbeRestoresConfigThroughTheOriginalConnection() async throws {
        let host = try FakeSSHHost { _ in "PasswordAuthentication yes\n" }
        let original = host.configText
        let sshd = try sshd(for: host)
        defer { sshd.stop() }
        // Call 1 builds the regular connection with the right key; every later call (the probe) gets a stranger's key.
        let stranger = try Self.freshPrivateKey()
        let pool = makePool { $0 == 1 ? TestKeys.ed25519PEM : stranger }
        let server = server(port: sshd.port, hostKey: try sshd.hostKeyLine)

        do {
            _ = try await PasswordAuthHardening.disable(on: server, using: pool, paths: host.paths)
            XCTFail("expected a rollback")
        } catch let error as PasswordAuthHardening.Failure {
            XCTAssertEqual(error, .lockedOutRestored)
        }
        XCTAssertEqual(host.configText, original, "the configuration must be back as it was")
        XCTAssertFalse(host.lockExists)
        await pool.disconnectAll()
    }
}
