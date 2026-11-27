import SwiftUI

/// Asks the user to confirm an unknown host key (trust on first use).
struct HostKeyPromptSheet: View {
    let challenge: HostKeyChallenge
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Подтвердите ключ сервера", systemImage: "lock.shield")
                .font(.title3.bold())
            Text("Вы подключаетесь к \(challenge.host):\(challenge.port) впервые (или host key был сброшен). Сверьте отпечаток с тем, что показывает панель вашего хостинга или команда ssh-keygen -lf /etc/ssh/ssh_host_\(challenge.keyType.replacingOccurrences(of: "ssh-", with: ""))_key.pub на сервере.")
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
