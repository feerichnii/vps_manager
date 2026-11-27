import Foundation
import Observation

/// Queues host-key confirmations (trust on first use) so the UI can present them one at a time.
@MainActor
@Observable
final class HostKeyPromptCenter {
    struct Pending: Identifiable {
        let id = UUID()
        let challenge: HostKeyChallenge
        let continuation: CheckedContinuation<Bool, Never>
    }

    private(set) var queue: [Pending] = []
    var current: Pending? { queue.first }

    func prompt(_ challenge: HostKeyChallenge) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.append(Pending(challenge: challenge, continuation: continuation))
        }
    }

    func resolve(_ accept: Bool) {
        guard !queue.isEmpty else { return }
        queue.removeFirst().continuation.resume(returning: accept)
    }
}
