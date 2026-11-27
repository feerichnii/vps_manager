import Foundation

/// Shell scripts that manage `~/.ssh/authorized_keys` on a remote Linux/Unix host.
enum AuthorizedKeys {
    /// Appends the key (idempotently) and fixes permissions. Prints `INSTALLED` or `EXISTS`.
    static func installScript(publicKeyLine: String) throws -> String {
        let info = try OpenSSHPublicInfo(authorizedKeysLine: publicKeyLine)
        let script = """
        set -e
        umask 077
        KEY=\(shellQuote(publicKeyLine.trimmingCharacters(in: .whitespacesAndNewlines)))
        B64=\(shellQuote(info.base64))
        mkdir -p "$HOME/.ssh"
        chmod 700 "$HOME/.ssh"
        F="$HOME/.ssh/authorized_keys"
        touch "$F"
        chmod 600 "$F"
        if [ -s "$F" ] && [ -n "$(tail -c1 "$F")" ]; then echo >> "$F"; fi
        if grep -qF -- "$B64" "$F"; then
          echo EXISTS
        else
          printf '%s\\n' "$KEY" >> "$F"
          echo INSTALLED
        fi
        if command -v restorecon >/dev/null 2>&1; then restorecon -R "$HOME/.ssh" >/dev/null 2>&1 || true; fi
        """
        return shellScript(script)
    }

    /// Removes every line containing the key blob. Prints `REVOKED` or `ABSENT`.
    static func revokeScript(publicKeyLine: String) throws -> String {
        let info = try OpenSSHPublicInfo(authorizedKeysLine: publicKeyLine)
        let script = """
        set -e
        B64=\(shellQuote(info.base64))
        F="$HOME/.ssh/authorized_keys"
        if [ ! -f "$F" ]; then echo ABSENT; exit 0; fi
        T="$(mktemp)"
        grep -vF -- "$B64" "$F" > "$T" || true
        if cmp -s "$T" "$F"; then
          rm -f "$T"
          echo ABSENT
        else
          cat "$T" > "$F"
          rm -f "$T"
          echo REVOKED
        fi
        """
        return shellScript(script)
    }

    /// Prints `PRESENT` or `ABSENT`.
    static func checkScript(publicKeyLine: String) throws -> String {
        let info = try OpenSSHPublicInfo(authorizedKeysLine: publicKeyLine)
        let script = """
        F="$HOME/.ssh/authorized_keys"
        if [ -f "$F" ] && grep -qF -- \(shellQuote(info.base64)) "$F"; then echo PRESENT; else echo ABSENT; fi
        """
        return shellScript(script)
    }
}
