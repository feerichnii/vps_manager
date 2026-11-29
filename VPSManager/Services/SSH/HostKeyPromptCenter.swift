import Foundation
import Observation

/// Queues host-key confirmations (trust on first use) so the UI can present them one at a time.
///
/// * Identical challenges (same host, port and fingerprint) share one question and one answer.
/// * An unanswered question resolves to "rejected" after `timeout`, so a closed window can never freeze a connection.
@MainActor
@Observable
final class HostKeyPromptCenter {
    struct Pending: Identifiable {
        let id = UUID()
        let challenge: HostKeyChallenge
        fileprivate(set) var waiters: [CheckedContinuation<Bool, Never>]
    }

    static let defaultTimeout: Duration = .seconds(120)

    private(set) var queue: [Pending] = []
    var current: Pending? { queue.first }

    /// Called when a new question is queued, so the app can bring itself to the user's attention.
    @ObservationIgnored var onNeedsAttention: (@MainActor (HostKeyChallenge) -> Void)?

    func prompt(_ challenge: HostKeyChallenge, timeout: Duration = HostKeyPromptCenter.defaultTimeout) async -> Bool {
        await withCheckedContinuation { continuation in
            let key = Self.key(challenge)
            if let index = queue.firstIndex(where: { Self.key($0.challenge) == key }) {
                queue[index].waiters.append(continuation)
                return
            }
            let pending = Pending(challenge: challenge, waiters: [continuation])
            queue.append(pending)
            onNeedsAttention?(challenge)
            let id = pending.id
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.expire(id)
            }
        }
    }

    /// Answers the question currently shown.
    func resolve(_ accept: Bool) {
        guard !queue.isEmpty else { return }
        finish(at: 0, accept: accept)
    }

    private func expire(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        finish(at: index, accept: false)
    }

    private func finish(at index: Int, accept: Bool) {
        let pending = queue.remove(at: index)
        for waiter in pending.waiters { waiter.resume(returning: accept) }
    }

    private static func key(_ challenge: HostKeyChallenge) -> String {
        "\(challenge.host.lowercased()):\(challenge.port)#\(challenge.fingerprint)"
    }
}
