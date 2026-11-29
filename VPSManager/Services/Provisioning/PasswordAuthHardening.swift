import Foundation

/// Disables SSH password login on the server safely:
/// backup (the last 3 are kept), `sshd -t` validation, a check of the *effective* configuration
/// (drop-ins, `Match` blocks), reload, a probe login on a separate connection and automatic rollback.
enum PasswordAuthHardening {
    struct Options: Equatable, Sendable {
        /// Also writes `PermitRootLogin prohibit-password` (root may still log in with a key).
        var prohibitRootPassword = false
    }

    /// Where sshd keeps its configuration. Overridden only by tests.
    struct Paths: Equatable, Sendable {
        var config = "/etc/ssh/sshd_config"
        var dropInDirectory = "/etc/ssh/sshd_config.d"
    }

    enum Failure: LocalizedError, Equatable {
        case needsPrivileges
        case configInvalid(String)
        case reloadFailed(String)
        case effectiveNotDisabled(String)
        case lockedOutRestored
        case lockedOut
        case unexpected(String)

        var errorDescription: String? {
            switch self {
            case .needsPrivileges:
                "Для изменения sshd_config нужен root или sudo без пароля. Вход по паролю не отключён."
            case .configInvalid(let output):
                "Проверка sshd -t не прошла, конфигурация восстановлена. \(output)"
            case .reloadFailed(let output):
                "Не удалось перезагрузить sshd, конфигурация восстановлена. \(output)"
            case .effectiveNotDisabled(let detail):
                "Настройка не действует: другой файл конфигурации или блок Match переопределяет её (\(detail.trimmingCharacters(in: .whitespaces))). Изменения откатены, вход по паролю остаётся включённым. Проверьте `sshd -T` на сервере."
            case .lockedOutRestored:
                "После изменения вход по ключу не прошёл проверку, поэтому конфигурация автоматически возвращена из резервной копии. Вход по паролю остаётся включённым."
            case .lockedOut:
                "После изменения вход по ключу перестал работать, а автоматически вернуть конфигурацию не удалось! Проверьте доступ через консоль хостинга. Резервные копии: sshd_config.vpsmanager-*.bak (docs/RECOVERY.md)."
            case .unexpected(let output):
                "Не удалось отключить вход по паролю: \(output)"
            }
        }
    }

    /// Keeps this many `sshd_config.vpsmanager-*.bak` files.
    static let backupsToKeep = 3

    /// Raw script body (before being wrapped into `sh -c`).
    static func scriptBody(options: Options = Options(), paths: Paths = Paths()) -> String {
        #"""
        set -e
        if [ "$(id -u)" -eq 0 ]; then
          SUDO=""
        elif sudo -n true 2>/dev/null; then
          SUDO="sudo -n"
        else
          echo "NEED_PRIVILEGES" >&2
          exit 20
        fi
        CFG=\#(shellQuote(paths.config))
        DROPDIR=\#(shellQuote(paths.dropInDirectory))
        DROPIN="$DROPDIR/00-vpsmanager.conf"
        BACKUP="$CFG.vpsmanager-$(date +%Y%m%d%H%M%S).bak"
        SSHD="$(command -v sshd || true)"
        [ -n "$SSHD" ] || SSHD=/usr/sbin/sshd
        WANT_ROOT=\#(options.prohibitRootPassword ? 1 : 0)
        $SUDO cp -p "$CFG" "$BACKUP"
        MODE=main
        if [ -d "$DROPDIR" ] && grep -qiE "^[[:space:]]*Include[[:space:]].*$(basename "$DROPDIR")" "$CFG"; then MODE=dropin; fi
        restore() {
          if [ "$MODE" = dropin ]; then $SUDO rm -f "$DROPIN"; else $SUDO cp -p "$BACKUP" "$CFG"; fi
        }
        reload_sshd() {
          $SUDO systemctl reload ssh 2>/dev/null || $SUDO systemctl reload sshd 2>/dev/null || $SUDO service ssh reload 2>/dev/null || $SUDO service sshd reload 2>/dev/null
        }
        # KbdInteractiveAuthentication is what PAM password prompts use. ChallengeResponseAuthentication is only
        # written where this sshd still knows the old name (newer versions treat it as a deprecated alias).
        KNOWN="$($SUDO "$SSHD" -T 2>/dev/null || true)"
        DIRECTIVES="PasswordAuthentication no
        KbdInteractiveAuthentication no"
        if printf '%s\n' "$KNOWN" | grep -qi '^challengeresponseauthentication'; then
          DIRECTIVES="$DIRECTIVES
        ChallengeResponseAuthentication no"
        fi
        if [ "$WANT_ROOT" = 1 ]; then
          DIRECTIVES="$DIRECTIVES
        PermitRootLogin prohibit-password"
        fi
        if [ "$MODE" = dropin ]; then
          # sshd takes the first value it sees; 00-* is read before 50-cloud-init.conf and friends.
          printf '%s\n' "$DIRECTIVES" | $SUDO tee "$DROPIN" >/dev/null
        else
          T="$(mktemp)"
          { printf '%s\n' "$DIRECTIVES"; cat "$CFG"; } > "$T"
          $SUDO cp "$T" "$CFG"
          rm -f "$T"
        fi
        if ! OUT="$($SUDO "$SSHD" -t 2>&1)"; then
          restore
          echo "SSHD_TEST_FAILED: $OUT" >&2
          exit 21
        fi
        # What sshd would really apply to this user, after drop-ins and Match blocks.
        ME="$(id -un)"
        EFF="$($SUDO "$SSHD" -T -C "user=$ME,host=localhost,addr=127.0.0.1" 2>/dev/null || $SUDO "$SSHD" -T 2>/dev/null || true)"
        value() { printf '%s\n' "$EFF" | awk -v k="$1" 'tolower($1)==k {print tolower($2); exit}'; }
        PA="$(value passwordauthentication)"
        KI="$(value kbdinteractiveauthentication)"
        PRL="$(value permitrootlogin)"
        BAD=""
        [ "$PA" = no ] || BAD="passwordauthentication=${PA:-unknown}"
        if [ -n "$KI" ] && [ "$KI" != no ]; then BAD="$BAD kbdinteractiveauthentication=$KI"; fi
        if [ "$WANT_ROOT" = 1 ]; then
          case "$PRL" in
            prohibit-password|without-password|forced-commands-only|no) ;;
            *) BAD="$BAD permitrootlogin=${PRL:-unknown}" ;;
          esac
        fi
        if [ -n "$BAD" ]; then
          restore
          echo "EFFECTIVE_NOT_DISABLED:$BAD" >&2
          exit 23
        fi
        if ! reload_sshd; then
          restore
          reload_sshd || true
          echo "RELOAD_FAILED" >&2
          exit 22
        fi
        ls -1 "$CFG".vpsmanager-*.bak 2>/dev/null | sort -r | tail -n +\#(backupsToKeep + 1) | while IFS= read -r OLD; do $SUDO rm -f "$OLD"; done || true
        echo "OK passwordauthentication=$PA kbdinteractiveauthentication=${KI:-n/a} permitrootlogin=${PRL:-n/a} backup=$BACKUP mode=$MODE"
        """#
    }

    static func script(options: Options = Options(), paths: Paths = Paths()) -> String {
        shellScript(scriptBody(options: options, paths: paths))
    }

    /// Restores the state recorded by a successful run (used when the follow-up login fails).
    static func restoreScript(backup: String, mode: String, paths: Paths = Paths()) -> String? {
        guard backup.hasPrefix(paths.config + ".vpsmanager-"), backup.hasSuffix(".bak"),
              backup.allSatisfy({ $0.isLetter || $0.isNumber || "/._-".contains($0) }),
              mode == "dropin" || mode == "main" else { return nil }
        let body = #"""
        set -e
        if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo -n"; fi
        if [ \#(shellQuote(mode)) = dropin ]; then
          $SUDO rm -f \#(shellQuote(paths.dropInDirectory + "/00-vpsmanager.conf"))
        else
          $SUDO cp -p \#(shellQuote(backup)) \#(shellQuote(paths.config))
        fi
        $SUDO systemctl reload ssh 2>/dev/null || $SUDO systemctl reload sshd 2>/dev/null || $SUDO service ssh reload 2>/dev/null || $SUDO service sshd reload 2>/dev/null
        echo RESTORED
        """#
        return shellScript(body)
    }

    struct Report: Equatable, Sendable {
        var summary: String
        var backup: String?
        var mode: String?
    }

    static func parseReport(_ stdout: String) -> Report {
        let line = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        func value(_ key: String) -> String? {
            line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        return Report(summary: line, backup: value("backup"), mode: value("mode"))
    }

    /// Runs the hardening, then proves key login still works on a *separate* connection while the original
    /// one stays open. If the probe fails, the configuration is restored through the original connection.
    static func disable(
        on server: ServerConfig,
        using pool: SSHConnectionPool,
        options: Options = Options(),
        paths: Paths = Paths()
    ) async throws -> String {
        let result = try await pool.run(script(options: options, paths: paths), on: server, timeout: 60)
        guard result.succeeded else {
            let output = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            switch result.exitCode {
            case 20: throw Failure.needsPrivileges
            case 21: throw Failure.configInvalid(output)
            case 22: throw Failure.reloadFailed(output)
            case 23: throw Failure.effectiveNotDisabled(output.replacingOccurrences(of: "EFFECTIVE_NOT_DISABLED:", with: ""))
            default: throw Failure.unexpected(output)
            }
        }
        let report = parseReport(result.stdout)

        var probeWorks = false
        for attempt in 0..<3 where !probeWorks {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            probeWorks = (try? await pool.probe(server)) == true
        }
        if !probeWorks {
            guard let backup = report.backup, let mode = report.mode,
                  let restore = restoreScript(backup: backup, mode: mode, paths: paths),
                  let restored = try? await pool.run(restore, on: server, timeout: 30),
                  restored.succeeded else {
                throw Failure.lockedOut
            }
            throw Failure.lockedOutRestored
        }
        return report.summary
    }
}
