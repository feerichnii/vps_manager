import Citadel
import XCTest
@testable import VPSManager

/// T07: a mutation over SSH is never resent once it may have started, and a lost answer is "unknown", not "failed".
final class RulesdDeadlineTests: XCTestCase {
    func testIdempotentCommandIsRetriedOnStaleConnection() {
        XCTAssertTrue(SSHConnectionPool.mayRetry(SSHError.connectionFailed("closed"), connected: false, idempotent: true))
        XCTAssertFalse(SSHConnectionPool.mayRetry(SSHError.connectionFailed("closed"), connected: true, idempotent: true))
    }

    func testMutationIsRetriedOnlyIfItNeverStarted() {
        XCTAssertTrue(SSHConnectionPool.mayRetry(SSHClientError.channelCreationFailed, connected: false, idempotent: false))
        XCTAssertFalse(
            SSHConnectionPool.mayRetry(SSHError.connectionFailed("closed"), connected: false, idempotent: false),
            "a dropped session after the command was sent must not resend the mutation"
        )
        XCTAssertFalse(SSHConnectionPool.mayRetry(SSHError.timeout("90 с"), connected: true, idempotent: false))
    }

    func testBrokenMutationIsInterruptedNotFailed() {
        XCTAssertEqual(
            SSHConnectionPool.failure(SSHError.connectionFailed("closed"), idempotent: false),
            .interrupted(SSHError.connectionFailed("closed").errorDescription!)
        )
        XCTAssertEqual(SSHConnectionPool.failure(SSHError.timeout("t"), idempotent: false), .timeout("t"))
        XCTAssertEqual(
            SSHConnectionPool.failure(SSHError.connectionFailed("closed"), idempotent: true),
            .connectionFailed("closed")
        )
        if case .interrupted = SSHConnectionPool.failure(SSHClientError.channelCreationFailed, idempotent: false) {
            XCTFail("a command that never started has a known outcome")
        }
    }

    func testLostAnswerOfMutationIsUnknownOutcome() {
        for error in [SSHError.timeout("150 с"), SSHError.interrupted("closed")] {
            let mapped = RulesdClient.unknownOutcome(error)
            let rulesd = mapped as? RulesdError
            XCTAssertEqual(rulesd?.kind, .timeout, "\(error)")
            XCTAssertTrue(rulesd?.errorDescription?.contains("Результат неизвестен") == true)
        }
        XCTAssertEqual(RulesdClient.unknownOutcome(SSHError.authenticationFailed) as? SSHError, .authenticationFailed)
    }

    func testClientWaitsLongerThanServerBudget() {
        let lock: TimeInterval = 15, recovery: TimeInterval = 30 + 10
        let serverApplyWorstCase = lock + recovery + 30 + 30 + 10 + recovery
        XCTAssertGreaterThan(RulesdClient.applyTimeout, serverApplyWorstCase)
        XCTAssertGreaterThan(RulesdClient.installTimeout, RulesdClient.applyTimeout)
        XCTAssertGreaterThan(RulesdClient.mutationTimeout, lock + recovery)
        XCTAssertGreaterThan(RulesdClient.linkAddTimeout, RulesdClient.mutationTimeout)
        // T12: after the answer is lost, polling is bounded and never resends the mutation.
        XCTAssertGreaterThan(RulesdClient.operationPollBudget, lock + recovery)
        XCTAssertLessThanOrEqual(RulesdClient.operationPollBudget, RulesdClient.applyTimeout)
    }
}
