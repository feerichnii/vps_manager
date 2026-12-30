import Foundation

/// Disables SSH password login on the server safely.
///
/// One operation = one UUID. Before touching anything the script takes a server-wide lock, snapshots
/// `sshd_config` and the drop-in (bytes, mode, owner, or the fact that the drop-in did not exist) into a root-only
/// operation directory, replaces files atomically, validates with `sshd -t` and the *effective* configuration for
/// the real connection (`sshd -T -C`), arms a server-side rollback timer and only then reloads sshd.
/// The app then proves key login on a separate connection and commits the operation (which cancels the timer).
/// If the probe fails the app restores by operation ID; if the app loses the connection the timer restores.
enum PasswordAuthHardening {
    struct Options: Equatable, Sendable {
        /// Also writes `PermitRootLogin prohibit-password` (root may still log in with a key).
        /// A stricter effective value (`no`, `forced-commands-only`) is never weakened, and a restriction written by
        /// an earlier run stays when this is false.
        var prohibitRootPassword = false
        /// The server restores the snapshot after this many seconds unless the operation was committed.
        var watchdogSeconds = 120
    }

    /// Where sshd keeps its configuration and where operations are recorded. Overridden only by tests.
    struct Paths: Equatable, Sendable {
        var config = "/etc/ssh/sshd_config"
        var dropInDirectory = "/etc/ssh/sshd_config.d"
        var stateDirectory = "/var/lib/vpsmanager/hardening"
        /// Where the boot-time recovery unit is installed. Overridden only by tests.
        var systemdDirectory = "/etc/systemd/system"
    }

    /// The boot-time recovery unit: runs before sshd and returns the snapshot of an operation the reboot cut off.
    static let recoveryUnit = "vpsmanager-hardening-recovery.service"

    enum Failure: LocalizedError, Equatable {
        case needsPrivileges
        case configInvalid(String)
        case reloadFailed(String)
        case effectiveNotDisabled(String)
        case busy(String)
        case watchdogUnavailable
        case lockedOutRestored
        case lockedOut
        case rolledBackByTimer
        case commitUnconfirmed(String)
        case recoveryRequired(String)
        case recoveryUnitFailed(String)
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
            case .busy(let detail):
                "На сервере уже идёт другая операция отключения пароля (\(detail.trimmingCharacters(in: .whitespaces))). Ничего не изменено. Дождитесь её завершения (не дольше пары минут). Если она оборвалась, повторите через 10 минут: приложение снимет старую блокировку само. Если блокировка осталась, нужен ручной откат: docs/RECOVERY.md."
            case .watchdogUnavailable:
                "На сервере нет systemd-run или setsid, поэтому нельзя поставить таймер автоматического отката. Без него менять sshd небезопасно, ничего не изменено."
            case .lockedOutRestored:
                "После изменения вход по ключу не прошёл проверку, поэтому конфигурация автоматически возвращена из снимка. Вход по паролю остаётся включённым."
            case .lockedOut:
                "После изменения вход по ключу не прошёл проверку, а вернуть конфигурацию через текущее соединение не удалось. Таймер на сервере вернёт её сам (по умолчанию через 2 минуты). Если доступ не появится, используйте консоль хостинга (docs/RECOVERY.md)."
            case .rolledBackByTimer:
                "Проверка входа заняла слишком долго, и таймер на сервере уже вернул прежнюю конфигурацию. Вход по паролю остаётся включённым, попробуйте ещё раз."
            case .commitUnconfirmed(let operation):
                "Вход по ключу работает, но подтвердить операцию \(operation) не удалось. Если подтверждение не дошло до сервера, таймер вернёт прежнюю конфигурацию. Проверьте состояние сервера (docs/RECOVERY.md)."
            case .recoveryRequired(let operation):
                "Не удалось автоматически вернуть конфигурацию sshd (операция \(operation)). Нужен ручной откат через консоль хостинга: docs/RECOVERY.md."
            case .recoveryUnitFailed(let detail):
                "Не удалось поставить службу восстановления sshd после перезагрузки (\(detail.trimmingCharacters(in: .whitespaces))). Без неё перезагрузка посреди операции оставила бы новый конфиг, поэтому ничего не изменено."
            case .unexpected(let output):
                "Не удалось отключить вход по паролю: \(output)"
            }
        }
    }

    /// Keeps this many `sshd_config.vpsmanager-*.bak` files and finished operation directories.
    static let backupsToKeep = 3

    /// Operation IDs are lowercase canonical UUIDs; anything else never reaches a shell.
    static func isValidOperationID(_ id: String) -> Bool {
        id.count == 36 && id == id.lowercased() && UUID(uuidString: id) != nil
    }

    /// Variables and functions shared by the main script, the watchdog, commit and restore. Expects `$SUDO`.
    private static func commonShell(paths: Paths) -> String {
        #"""
        CFG=\#(shellQuote(paths.config))
        DROPDIR=\#(shellQuote(paths.dropInDirectory))
        DROPIN="$DROPDIR/00-vpsmanager.conf"
        STATE=\#(shellQuote(paths.stateDirectory))
        LOCK="$STATE/.lock"
        SSHD="$(command -v sshd || true)"
        [ -n "$SSHD" ] || SSHD=/usr/sbin/sshd
        # Identity of the current boot; tests point it at a file of their own.
        BOOT_ID_FILE="${VPSMANAGER_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
        reload_sshd() {
          $SUDO systemctl reload ssh 2>/dev/null || $SUDO systemctl reload sshd 2>/dev/null || $SUDO service ssh reload 2>/dev/null || $SUDO service sshd reload 2>/dev/null
        }
        restore_files() {
          $SUDO cp -p "$1/sshd_config" "$CFG.restore-vpsmanager" && $SUDO mv -f "$CFG.restore-vpsmanager" "$CFG" || return 1
          if $SUDO test -f "$1/dropin.absent"; then
            $SUDO rm -f "$DROPIN" || return 1
          elif $SUDO test -f "$1/dropin"; then
            $SUDO cp -p "$1/dropin" "$DROPIN.restore-vpsmanager" && $SUDO mv -f "$DROPIN.restore-vpsmanager" "$DROPIN" || return 1
          fi
        }
        release_lock() {
          if [ "$($SUDO cat "$LOCK/op" 2>/dev/null)" = "$(basename "$1")" ]; then $SUDO rm -rf "$LOCK"; fi
        }
        # Boot-time recovery of one operation directory: an undecided operation from an earlier boot lost its
        # timer with the reboot, so its snapshot comes back before sshd starts. Decided ones are left alone.
        recover_op() {
          op="$1"
          cur="$(cat "$BOOT_ID_FILE" 2>/dev/null || true)"
          if [ -n "$cur" ] && [ "$(cat "$op/boot" 2>/dev/null || true)" = "$cur" ]; then return 0; fi
          [ -f "$op/committed" ] && return 0
          mkdir "$op/decided" 2>/dev/null || return 0
          # sshd -t needs the privilege-separation directory, and nothing has created it yet this early in boot.
          if restore_files "$op" && { mkdir -p /run/sshd 2>/dev/null || true; } && "$SSHD" -t >/dev/null 2>&1; then
            touch "$op/restored" "$op/restored_at_boot"
            release_lock "$op"
            reload_sshd || true
          else
            touch "$op/recovery_required"
          fi
        }
        wait_outcome() {
          i=0
          while [ $i -lt 30 ]; do
            for s in committed restored recovery_required; do
              if $SUDO test -f "$1/$s"; then echo "$s"; return 0; fi
            done
            sleep 1
            i=$((i + 1))
          done
          echo unknown
        }
        """#
    }

    private static let privileges = #"""
    if [ "$(id -u)" -eq 0 ]; then
      SUDO=""
    elif sudo -n true 2>/dev/null; then
      SUDO="sudo -n"
    else
      echo "NEED_PRIVILEGES" >&2
      exit 20
    fi
    """#

    /// Raw script body (before being wrapped into `sh -c`).
    static func scriptBody(
        options: Options = Options(),
        paths: Paths = Paths(),
        operationID: String = UUID().uuidString.lowercased()
    ) -> String {
        precondition(isValidOperationID(operationID))
        let op = paths.stateDirectory + "/" + operationID
        let seconds = max(1, options.watchdogSeconds)
        let staleMinutes = max(10, seconds / 60 * 2 + 5)
        // How long the watchdog waits for the main script before its own timer starts (the script has a 60 s
        // SSH timeout on the app side; sshd -t/-T and reload normally take well under that).
        let mutatorBudget = max(60, seconds)
        return #"""
        set -e
        \#(privileges)
        \#(commonShell(paths: paths))
        ID=\#(shellQuote(operationID))
        OP="$STATE/$ID"
        WANT_ROOT=\#(options.prohibitRootPassword ? 1 : 0)
        BEGIN_MARK="# vpsmanager-hardening begin"
        END_MARK="# vpsmanager-hardening end"
        LOCKED=0 MUTATED=0 RELOAD_TRIED=0 DONE=0 ROLLED=0 T=""
        rollback() {
          [ "$ROLLED" = 1 ] && return 0
          ROLLED=1
          if [ "$MUTATED" = 1 ]; then
            # The watchdog may have fired already; whoever creates "decided" owns the outcome.
            $SUDO mkdir "$OP/decided" 2>/dev/null || return 0
            if ! restore_files "$OP"; then
              $SUDO touch "$OP/recovery_required" || true
              return 1
            fi
            if [ "$RELOAD_TRIED" = 1 ]; then reload_sshd || true; fi
            $SUDO touch "$OP/restored" || true
          elif [ "$LOCKED" = 1 ]; then
            $SUDO rm -rf "$OP" || true
          fi
          if [ "$LOCKED" = 1 ]; then release_lock "$OP"; fi
        }
        fail() {
          code="$1"
          shift
          if ! rollback; then
            DONE=1
            echo "RECOVERY_REQUIRED op=$ID: $*" >&2
            exit 26
          fi
          DONE=1
          echo "$*" >&2
          exit "$code"
        }
        on_exit() {
          if [ -n "$T" ]; then $SUDO rm -f "$T" 2>/dev/null || true; fi
          if [ "$DONE" != 1 ]; then rollback || true; fi
        }
        trap on_exit EXIT
        trap 'exit 129' HUP INT TERM

        # Evaluate sshd exactly for this connection; an unknown answer is an error, never a fallback.
        set -- ${SSH_CONNECTION:-}
        [ $# -ge 4 ] || fail 23 "EFFECTIVE_NOT_DISABLED:connection=unknown (SSH_CONNECTION is empty)"
        ME="$(id -un)"
        CONN="user=$ME,host=$1,addr=$1,laddr=$3,lport=$4"
        effective() { $SUDO "$SSHD" -T -C "$CONN" 2>/dev/null; }
        value() { printf '%s\n' "$1" | awk -v k="$2" 'tolower($1)==k {print tolower($2); exit}'; }
        arm_watchdog() {
          $SUDO tee "$OP/watchdog.sh" >/dev/null <<'VPSMANAGER_WATCHDOG'
        SUDO=""
        \#(commonShell(paths: paths))
        OP=\#(shellQuote(op))
        touch "$OP/watchdog.started" 2>/dev/null || exit 1
        PID="$(cat "$OP/pid" 2>/dev/null || true)"
        # The mutator normally exits within seconds; a hung one (sshd -T, reload) must not hold the rollback
        # forever, so the wait for it is bounded too.
        waited=0
        while [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null && [ "$waited" -lt \#(mutatorBudget) ]; do
          sleep 1
          waited=$((waited + 1))
        done
        sleep \#(seconds)
        mkdir "$OP/decided" 2>/dev/null || exit 0
        if restore_files "$OP" && "$SSHD" -t >/dev/null 2>&1 && reload_sshd; then
          touch "$OP/restored"
          release_lock "$OP"
        else
          touch "$OP/recovery_required"
        fi
        VPSMANAGER_WATCHDOG
          if command -v systemd-run >/dev/null 2>&1 &&
             $SUDO systemd-run --unit="vpsmanager-hardening-$ID" --collect --quiet /bin/sh "$OP/watchdog.sh" >/dev/null 2>&1; then
            WATCHDOG=systemd-run
          elif command -v setsid >/dev/null 2>&1; then
            $SUDO setsid nohup /bin/sh "$OP/watchdog.sh" </dev/null >/dev/null 2>&1 &
            WATCHDOG=setsid
          else
            fail 25 "NO_WATCHDOG"
          fi
          i=0
          while [ $i -lt 5 ]; do
            $SUDO test -f "$OP/watchdog.started" && return 0
            sleep 1
            i=$((i + 1))
          done
          fail 25 "NO_WATCHDOG_START"
        }

        # No rollback timer, no change.
        command -v systemd-run >/dev/null 2>&1 || command -v setsid >/dev/null 2>&1 || fail 25 "NO_WATCHDOG"

        $SUDO mkdir -p "$STATE"
        $SUDO chmod 700 "$STATE"
        BOOT="$(cat "$BOOT_ID_FILE" 2>/dev/null || true)"
        # A lock is abandoned when the server rebooted since (the rollback timer died with it) or when it is much
        # older than the timer. The current configuration is kept: this very connection proves that it lets us in.
        # An operation that needs manual recovery keeps its lock.
        take_over_lock() {
          OLD="$($SUDO cat "$LOCK/op" 2>/dev/null || true)"
          OLDBOOT="$($SUDO cat "$LOCK/boot" 2>/dev/null || true)"
          if [ -z "$BOOT" ] || [ -z "$OLDBOOT" ] || [ "$BOOT" = "$OLDBOOT" ]; then
            [ -n "$($SUDO find "$LOCK" -maxdepth 0 -mmin +\#(staleMinutes) 2>/dev/null)" ] || return 1
          fi
          if [ -n "$OLD" ]; then
            printf '%s\n' "$OLD" | grep -Eq '^[0-9a-f-]{36}$' || return 1
          fi
          # An operation that still needs a human keeps its lock; a decided one (committed/restored) may go.
          if [ -n "$OLD" ] && $SUDO test -d "$STATE/$OLD/decided" &&
             ! $SUDO test -f "$STATE/$OLD/committed" && ! $SUDO test -f "$STATE/$OLD/restored"; then
            return 1
          fi
          # One taker at a time: "claim" is created atomically next to the lock, because creating anything inside
          # it would reset the lock's age. The lock directory itself is never removed or renamed, so a fresh owner
          # can never lose it to a late taker. A claim left by a killed taker expires.
          CLAIM="$STATE/.claim"
          if ! $SUDO mkdir "$CLAIM" 2>/dev/null; then
            [ -n "$($SUDO find "$CLAIM" -maxdepth 0 -mmin +\#(staleMinutes) 2>/dev/null)" ] || return 1
            $SUDO rmdir "$CLAIM" 2>/dev/null || true
            $SUDO mkdir "$CLAIM" 2>/dev/null || return 1
          fi
          # Still the same abandoned lock? A fresh owner has another op (or none yet) and a young directory.
          if ! $SUDO test -d "$LOCK" || [ "$($SUDO cat "$LOCK/op" 2>/dev/null || true)" != "$OLD" ] ||
             { { [ -z "$BOOT" ] || [ -z "$OLDBOOT" ] || [ "$BOOT" = "$OLDBOOT" ]; } &&
               [ -z "$($SUDO find "$LOCK" -maxdepth 0 -mmin +\#(staleMinutes) 2>/dev/null)" ]; }; then
            $SUDO rmdir "$CLAIM" 2>/dev/null || true
            return 1
          fi
          if [ -n "$OLD" ] && $SUDO test -d "$STATE/$OLD"; then
            if $SUDO mkdir "$STATE/$OLD/decided" 2>/dev/null; then
              $SUDO touch "$STATE/$OLD/abandoned"
            elif ! $SUDO test -f "$STATE/$OLD/committed" && ! $SUDO test -f "$STATE/$OLD/restored"; then
              $SUDO rmdir "$CLAIM" 2>/dev/null || true
              return 1
            fi
          fi
          printf '%s\n' "$BOOT" | $SUDO tee "$LOCK/boot" >/dev/null
          printf '%s\n' "$ID" | $SUDO tee "$LOCK/op" >/dev/null
          $SUDO touch "$LOCK"
          $SUDO rmdir "$CLAIM" 2>/dev/null || true
        }
        if ! $SUDO mkdir "$LOCK" 2>/dev/null && ! take_over_lock; then
          fail 24 "BUSY op=$($SUDO cat "$LOCK/op" 2>/dev/null || echo unknown)"
        fi
        LOCKED=1
        printf '%s\n' "$BOOT" | $SUDO tee "$LOCK/boot" >/dev/null
        printf '%s\n' "$ID" | $SUDO tee "$LOCK/op" >/dev/null

        $SUDO mkdir -m 700 "$OP"
        printf '%s\n' "$$" | $SUDO tee "$OP/pid" >/dev/null
        printf '%s\n' "$BOOT" | $SUDO tee "$OP/boot" >/dev/null
        $SUDO cp -p "$CFG" "$OP/sshd_config"
        if $SUDO test -e "$DROPIN"; then $SUDO cp -p "$DROPIN" "$OP/dropin"; else $SUDO touch "$OP/dropin.absent"; fi
        BACKUP="$CFG.vpsmanager-$(date +%Y%m%d%H%M%S).bak"
        $SUDO cp -p "$CFG" "$BACKUP"

        MODE=main
        if [ -d "$DROPDIR" ] && $SUDO grep -qiE "^[[:space:]]*Include[[:space:]].*$(basename "$DROPDIR")" "$CFG"; then MODE=dropin; fi

        BEFORE="$(effective)" || fail 23 "EFFECTIVE_NOT_DISABLED:sshd -T -C failed"
        [ -n "$BEFORE" ] || fail 23 "EFFECTIVE_NOT_DISABLED:sshd -T -C returned nothing"
        # KbdInteractiveAuthentication is what PAM password prompts use. ChallengeResponseAuthentication is only
        # written where this sshd still knows the old name (newer versions treat it as a deprecated alias).
        DIRECTIVES="PasswordAuthentication no
        KbdInteractiveAuthentication no"
        if printf '%s\n' "$BEFORE" | grep -qi '^challengeresponseauthentication'; then
          DIRECTIVES="$DIRECTIVES
        ChallengeResponseAuthentication no"
        fi
        # PermitRootLogin that our own file or block already sets. It is rewritten below, so a restriction from an
        # earlier run has to be carried over even when this run does not ask for it.
        if [ "$MODE" = dropin ]; then
          OURS="$($SUDO cat "$DROPIN" 2>/dev/null || true)"
        else
          OURS="$($SUDO awk -v b="$BEGIN_MARK" -v e="$END_MARK" '$0==b {s=1; next} $0==e {s=0} s' "$CFG")"
        fi
        ROOT="$(value "$OURS" permitrootlogin)"
        case "$ROOT" in prohibit-password|without-password|forced-commands-only|no) ;; *) ROOT="" ;; esac
        if [ "$WANT_ROOT" = 1 ]; then
          case "$(value "$BEFORE" permitrootlogin)" in
            no|forced-commands-only) ;;
            *) ROOT=prohibit-password ;;
          esac
        fi
        if [ -n "$ROOT" ]; then
          DIRECTIVES="$DIRECTIVES
        PermitRootLogin $ROOT"
        fi

        # Rollback timer is armed before the first config mutation: a killed session still has server-side recovery.
        # The transient timer dies with a reboot; this unit runs before sshd on the next boot and returns the
        # snapshot of an operation that never reached commit. Installed (idempotently) before the first change.
        RECOVERY=none
        if command -v systemctl >/dev/null 2>&1 && [ -d \#(shellQuote(paths.systemdDirectory)) ]; then
          $SUDO tee "$STATE/recover.sh" >/dev/null <<'VPSMANAGER_RECOVER'
        #!/bin/sh
        SUDO=""
        \#(commonShell(paths: paths))
        for d in "$STATE"/*-*-*-*-*; do
          [ -d "$d" ] || continue
          recover_op "$d"
        done
        exit 0
        VPSMANAGER_RECOVER
          $SUDO chmod 700 "$STATE/recover.sh"
          T="$($SUDO mktemp \#(shellQuote(paths.systemdDirectory))/.vpsmanager-unit.XXXXXX)"
          $SUDO tee "$T" >/dev/null <<VPSMANAGER_UNIT
        [Unit]
        Description=VPS Manager: return sshd_config after a hardening cut off by a reboot
        DefaultDependencies=no
        After=local-fs.target
        Before=ssh.service sshd.service ssh.socket sshd.socket sysinit.target

        [Service]
        Type=oneshot
        ExecStart=/bin/sh $STATE/recover.sh

        [Install]
        WantedBy=sysinit.target
        VPSMANAGER_UNIT
          $SUDO chmod 644 "$T"
          $SUDO mv -f "$T" \#(shellQuote(paths.systemdDirectory))/\#(recoveryUnit)
          T=""
          if ! OUT="$($SUDO systemctl daemon-reload 2>&1 && $SUDO systemctl enable --quiet \#(recoveryUnit) 2>&1)"; then
            fail 28 "RECOVERY_UNIT_FAILED: $OUT"
          fi
          RECOVERY=unit
        fi

        arm_watchdog

        # New content goes to a temp file next to the target (same filesystem), then an atomic rename.
        if [ "$MODE" = dropin ]; then
          # sshd takes the first value it sees; 00-* is read before 50-cloud-init.conf and friends.
          T="$($SUDO mktemp "$DROPDIR/.vpsmanager-new.XXXXXX")"
          if $SUDO test -e "$DROPIN"; then $SUDO cp -p "$DROPIN" "$T"; else $SUDO chmod 644 "$T"; fi
          printf '%s\n' "$DIRECTIVES" | $SUDO tee "$T" >/dev/null
          MUTATED=1
          $SUDO mv -f "$T" "$DROPIN"
        else
          T="$($SUDO mktemp "$CFG.new-vpsmanager.XXXXXX")"
          $SUDO cp -p "$CFG" "$T"
          # A previous run's block is replaced, not stacked.
          REST="$($SUDO awk -v b="$BEGIN_MARK" -v e="$END_MARK" '$0==b {s=1; next} $0==e {s=0; next} !s' "$CFG")"
          printf '%s\n%s\n%s\n%s\n' "$BEGIN_MARK" "$DIRECTIVES" "$END_MARK" "$REST" | $SUDO tee "$T" >/dev/null
          MUTATED=1
          $SUDO mv -f "$T" "$CFG"
        fi
        T=""

        if ! OUT="$($SUDO "$SSHD" -t 2>&1)"; then
          fail 21 "SSHD_TEST_FAILED: $OUT"
        fi
        # What sshd would really apply to this connection, after drop-ins and Match blocks.
        EFF="$(effective)" || fail 23 "EFFECTIVE_NOT_DISABLED:sshd -T -C failed"
        [ -n "$EFF" ] || fail 23 "EFFECTIVE_NOT_DISABLED:sshd -T -C returned nothing"
        PA="$(value "$EFF" passwordauthentication)"
        KI="$(value "$EFF" kbdinteractiveauthentication)"
        PRL="$(value "$EFF" permitrootlogin)"
        BAD=""
        [ "$PA" = no ] || BAD="passwordauthentication=${PA:-unknown}"
        if [ -n "$KI" ] && [ "$KI" != no ]; then BAD="$BAD kbdinteractiveauthentication=$KI"; fi
        if [ "$WANT_ROOT" = 1 ]; then
          case "$PRL" in
            prohibit-password|without-password|forced-commands-only|no) ;;
            *) BAD="$BAD permitrootlogin=${PRL:-unknown}" ;;
          esac
        fi
        [ -z "$BAD" ] || fail 23 "EFFECTIVE_NOT_DISABLED:$BAD"

        # Warn when some Match block still enables password auth for other users/addresses. This does not fail the
        # operation for the current connection; it only explains that the hardening is not global.
        MATCH_WARN="$($SUDO awk '
          function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
          FNR == 1 { ctx="" }
          {
            line=$0
            sub(/[[:space:]]*#.*/, "", line)
            line=trim(line)
            if (line == "") next
            lower=tolower(line)
            if (index(lower, "match ") == 1) { ctx=line; next }
            split(lower, a, /[[:space:]]+/)
            key=a[1]
            val=(length(a) > 1 ? a[2] : "")
            if (ctx != "" && (key == "passwordauthentication" || key == "kbdinteractiveauthentication" || key == "challengeresponseauthentication") && val == "yes") {
              w = ctx " => " key "=" val
              if (!(w in seen)) { seen[w]=1; print w }
            }
          }
        ' "$CFG" "$DROPDIR"/*.conf 2>/dev/null || true)"
        WARN=""
        if [ -n "$MATCH_WARN" ]; then
          WARN="$(printf '%s' "$MATCH_WARN" | tr '\n' ';' | sed 's/;*$//')"
        fi

        RELOAD_TRIED=1
        reload_sshd || fail 22 "RELOAD_FAILED"
        ls -1 "$CFG".vpsmanager-*.bak 2>/dev/null | sort -r | tail -n +\#(backupsToKeep + 1) | while IFS= read -r OLD; do $SUDO rm -f "$OLD"; done || true
        DONE=1
        if [ -n "$WARN" ]; then
          echo "OK passwordauthentication=$PA kbdinteractiveauthentication=${KI:-n/a} permitrootlogin=${PRL:-n/a} backup=$BACKUP mode=$MODE op=$ID watchdog=$WATCHDOG recovery=$RECOVERY warning_match=$WARN"
        else
          echo "OK passwordauthentication=$PA kbdinteractiveauthentication=${KI:-n/a} permitrootlogin=${PRL:-n/a} backup=$BACKUP mode=$MODE op=$ID watchdog=$WATCHDOG recovery=$RECOVERY"
        fi
        """#
    }

    static func script(
        options: Options = Options(),
        paths: Paths = Paths(),
        operationID: String = UUID().uuidString.lowercased()
    ) -> String {
        shellScript(scriptBody(options: options, paths: paths, operationID: operationID))
    }

    /// Confirms a verified operation: cancels the rollback timer under the same lock and releases the lock.
    /// Exit 27 means the timer already restored the old configuration, 26 that recovery is required.
    static func commitScript(operationID: String, paths: Paths = Paths()) -> String? {
        guard isValidOperationID(operationID) else { return nil }
        return shellScript(#"""
        set -e
        \#(privileges)
        \#(commonShell(paths: paths))
        OP="$STATE/"\#(shellQuote(operationID))
        $SUDO test -d "$OP" || { echo "UNKNOWN_OPERATION" >&2; exit 1; }
        if $SUDO mkdir "$OP/decided" 2>/dev/null; then
          $SUDO touch "$OP/committed"
          release_lock "$OP"
          $SUDO ls -1t "$STATE" 2>/dev/null | grep -E '^[0-9a-f-]{36}$' | tail -n +\#(backupsToKeep + 1) | while IFS= read -r OLD; do
            if $SUDO test -d "$STATE/$OLD/decided"; then $SUDO rm -rf "$STATE/$OLD"; fi
          done || true
          echo "COMMITTED"
          exit 0
        fi
        case "$(wait_outcome "$OP")" in
          committed) echo "COMMITTED" ;;
          restored) echo "ROLLED_BACK" >&2; exit 27 ;;
          *) echo "RECOVERY_REQUIRED" >&2; exit 26 ;;
        esac
        """#)
    }

    /// Returns `sshd_config` and the drop-in to the exact bytes and metadata recorded before the operation
    /// (an absent drop-in is removed), validates and reloads sshd. Exit 26 means manual recovery is required.
    static func restoreScript(operationID: String, paths: Paths = Paths()) -> String? {
        guard isValidOperationID(operationID) else { return nil }
        return shellScript(#"""
        set -e
        \#(privileges)
        \#(commonShell(paths: paths))
        OP="$STATE/"\#(shellQuote(operationID))
        $SUDO test -d "$OP" || { echo "RECOVERY_REQUIRED: unknown operation" >&2; exit 26; }
        if $SUDO mkdir "$OP/decided" 2>/dev/null; then
          if restore_files "$OP" && $SUDO "$SSHD" -t >/dev/null 2>&1 && reload_sshd; then
            $SUDO touch "$OP/restored"
            release_lock "$OP"
            echo "RESTORED"
            exit 0
          fi
          $SUDO touch "$OP/recovery_required" || true
          echo "RECOVERY_REQUIRED" >&2
          exit 26
        fi
        case "$(wait_outcome "$OP")" in
          restored) echo "RESTORED" ;;
          committed) echo "ALREADY_COMMITTED" >&2; exit 1 ;;
          *) echo "RECOVERY_REQUIRED" >&2; exit 26 ;;
        esac
        """#)
    }

    struct Report: Equatable, Sendable {
        var summary: String
        var backup: String?
        var mode: String?
        var operationID: String?
        /// `Match` blocks that still allow passwords for other users or addresses (`warning_match=`), if any.
        var matchWarning: String?
        /// `unit` — the boot-time recovery unit is installed; `none` — no systemd, a reboot mid-operation is not covered.
        var recovery: String?

        /// What the user reads. The raw `OK …` line stays in `summary` for logs and tests.
        var message: String {
            var text = "Вход по паролю отключён"
            if let mode { text += mode == "dropin" ? " (файл в sshd_config.d)" : " (блок в sshd_config)" }
            if let backup { text += ", резервная копия \(backup)" }
            text += "."
            if recovery == "none" {
                text += " На сервере нет systemd: перезагрузка посреди операции не откатывается автоматически."
            }
            if let matchWarning {
                text += " Внимание: для других пользователей или адресов пароль остаётся разрешён — "
                    + matchWarning.replacingOccurrences(of: ";", with: "; ") + ". Проверьте блоки Match в sshd_config."
            }
            return text
        }
    }

    static func parseReport(_ stdout: String) -> Report {
        let line = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        // The warning is the last field and contains spaces.
        let tail = line.range(of: " warning_match=")
        let fields = tail.map { line[..<$0.lowerBound] } ?? line[...]
        let warning = tail.map { line[$0.upperBound...].trimmingCharacters(in: .whitespaces) } ?? ""
        func value(_ key: String) -> String? {
            fields.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        return Report(
            summary: line, backup: value("backup"), mode: value("mode"), operationID: value("op"),
            matchWarning: warning.isEmpty ? nil : warning,
            recovery: value("recovery")
        )
    }

    /// Runs the hardening, then proves key login still works on a *separate* connection while the original
    /// one stays open, and commits. If the probe fails, the snapshot is restored through the original connection;
    /// if that connection is gone too, the server-side timer restores it.
    static func disable(
        on server: ServerConfig,
        using pool: SSHConnectionPool,
        options: Options = Options(),
        paths: Paths = Paths()
    ) async throws -> String {
        let operationID = UUID().uuidString.lowercased()
        let result = try await pool.run(
            script(options: options, paths: paths, operationID: operationID), on: server, timeout: 60
        )
        guard result.succeeded else {
            let output = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            switch result.exitCode {
            case 20: throw Failure.needsPrivileges
            case 21: throw Failure.configInvalid(output)
            case 22: throw Failure.reloadFailed(output)
            case 23: throw Failure.effectiveNotDisabled(output.replacingOccurrences(of: "EFFECTIVE_NOT_DISABLED:", with: ""))
            case 24: throw Failure.busy(output)
            case 25: throw Failure.watchdogUnavailable
            case 26: throw Failure.recoveryRequired(operationID)
            case 28: throw Failure.recoveryUnitFailed(output.replacingOccurrences(of: "RECOVERY_UNIT_FAILED:", with: ""))
            default: throw Failure.unexpected(output)
            }
        }
        let report = parseReport(result.stdout)

        var probeWorks = false
        for attempt in 0..<3 where !probeWorks {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            probeWorks = (try? await pool.probe(server)) == true
        }
        guard probeWorks else {
            guard let restore = restoreScript(operationID: operationID, paths: paths),
                  let restored = try? await pool.run(restore, on: server, timeout: 60) else {
                throw Failure.lockedOut
            }
            if restored.succeeded { throw Failure.lockedOutRestored }
            if restored.exitCode == 26 { throw Failure.recoveryRequired(operationID) }
            throw Failure.lockedOut
        }

        guard let commit = commitScript(operationID: operationID, paths: paths),
              let committed = try? await pool.run(commit, on: server, timeout: 60) else {
            throw Failure.commitUnconfirmed(operationID)
        }
        switch committed.exitCode {
        case 0: return report.message
        case 27: throw Failure.rolledBackByTimer
        case 26: throw Failure.recoveryRequired(operationID)
        default: throw Failure.commitUnconfirmed(operationID)
        }
    }
}
