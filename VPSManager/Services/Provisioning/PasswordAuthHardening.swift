import Foundation

/// Disables SSH password login on the server (`PasswordAuthentication no`) safely:
/// backup, `sshd -t` validation, reload, automatic rollback on failure.
enum PasswordAuthHardening {
    enum Failure: LocalizedError {
        case needsPrivileges
        case configInvalid(String)
        case reloadFailed(String)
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
            case .lockedOut:
                "После изменения вход по ключу перестал работать! Проверьте доступ через консоль хостинга. Резервная копия: sshd_config.vpsmanager-*.bak."
            case .unexpected(let output):
                "Не удалось отключить вход по паролю: \(output)"
            }
        }
    }

    /// Raw script body (before being wrapped into `sh -c`).
    static let scriptBody = """
    set -e
    if [ "$(id -u)" -eq 0 ]; then
      SUDO=""
    elif sudo -n true 2>/dev/null; then
      SUDO="sudo -n"
    else
      echo "NEED_PRIVILEGES" >&2
      exit 20
    fi
    CFG=/etc/ssh/sshd_config
    DROPDIR=/etc/ssh/sshd_config.d
    DROPIN="$DROPDIR/00-vpsmanager.conf"
    BACKUP="$CFG.vpsmanager-$(date +%Y%m%d%H%M%S).bak"
    SSHD="$(command -v sshd || true)"
    [ -n "$SSHD" ] || SSHD=/usr/sbin/sshd
    $SUDO cp -p "$CFG" "$BACKUP"
    MODE=main
    if [ -d "$DROPDIR" ] && grep -qiE '^[[:space:]]*Include[[:space:]].*sshd_config\\.d' "$CFG"; then MODE=dropin; fi
    restore() {
      if [ "$MODE" = dropin ]; then $SUDO rm -f "$DROPIN"; else $SUDO cp -p "$BACKUP" "$CFG"; fi
    }
    if [ "$MODE" = dropin ]; then
      # sshd takes the first value it sees; 00-* is read before 50-cloud-init.conf and friends.
      printf 'PasswordAuthentication no\\nChallengeResponseAuthentication no\\n' | $SUDO tee "$DROPIN" >/dev/null
    else
      T="$(mktemp)"
      { printf 'PasswordAuthentication no\\nChallengeResponseAuthentication no\\n'; cat "$CFG"; } > "$T"
      $SUDO cp "$T" "$CFG"
      rm -f "$T"
    fi
    if ! OUT="$($SUDO "$SSHD" -t 2>&1)"; then
      restore
      echo "SSHD_TEST_FAILED: $OUT" >&2
      exit 21
    fi
    if ! { $SUDO systemctl reload ssh 2>/dev/null || $SUDO systemctl reload sshd 2>/dev/null || $SUDO service ssh reload 2>/dev/null || $SUDO service sshd reload 2>/dev/null; }; then
      restore
      echo "RELOAD_FAILED" >&2
      exit 22
    fi
    EFFECTIVE="$($SUDO "$SSHD" -T 2>/dev/null | grep -i '^passwordauthentication' || true)"
    echo "OK $EFFECTIVE backup=$BACKUP mode=$MODE"
    """

    static var script: String { shellScript(scriptBody) }

    /// Runs the hardening, then re-checks key login on a fresh connection.
    /// Throws `Failure.lockedOut` if the follow-up login fails.
    static func disable(on server: ServerConfig, using pool: SSHConnectionPool) async throws -> String {
        let result = try await pool.run(script, on: server, timeout: 60)
        guard result.succeeded else {
            let output = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            switch result.exitCode {
            case 20: throw Failure.needsPrivileges
            case 21: throw Failure.configInvalid(output)
            case 22: throw Failure.reloadFailed(output)
            default: throw Failure.unexpected(output)
            }
        }

        // Fresh connection proves key login still works after the reload.
        await pool.forget(server.id)
        do {
            let check = try await pool.run("echo vpsmanager-ok", on: server, timeout: 20)
            guard check.stdout.contains("vpsmanager-ok") else { throw Failure.lockedOut }
        } catch {
            throw Failure.lockedOut
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
