import SwiftUI

/// Asks the user to confirm an unknown host key (trust on first use).
struct HostKeyPromptSheet: View {
    let challenge: HostKeyChallenge
    let onDecision: (Bool) -> Void

    private var intro: String {
        let address = "\(challenge.host):\(challenge.port)"
        return challenge.warning == nil
            ? "Вы подключаетесь к \(address) впервые (или host key был сброшен)."
            : "Сервер \(address) предъявил не тот ключ, который уже известен этому Mac."
    }

    /// `ecdsa-sha2-nistp256` lives in `ssh_host_ecdsa_key.pub`, `ssh-ed25519` in `ssh_host_ed25519_key.pub`.
    private var keyFileName: String {
        let type = challenge.keyType.hasPrefix("ecdsa") ? "ecdsa" : challenge.keyType.replacingOccurrences(of: "ssh-", with: "")
        return "ssh_host_\(type)_key.pub"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Подтвердите ключ сервера", systemImage: "lock.shield")
                .font(.title3.bold())
            if let warning = challenge.warning {
                NoticeBanner(health: .warning, title: "Ключ отличается от known_hosts", message: warning)
            }
            Text("\(intro) Сверьте отпечаток с тем, что показывает панель вашего хостинга или команда ssh-keygen -lf /etc/ssh/\(keyFileName) на сервере.")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Тип: \(challenge.keyType)").font(.caption)
                Text(challenge.fingerprint)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("Отклонить", role: .cancel) { onDecision(false) }
                Button("Доверять и продолжить") { onDecision(true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }
}
