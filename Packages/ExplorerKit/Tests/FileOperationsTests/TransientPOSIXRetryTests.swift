import Darwin
import XCTest
@testable import FileOperations

final class TransientPOSIXRetryTests: XCTestCase {
    func testImmediateSuccessDoesNotSleep() {
        var sleeps: [UInt64] = []
        let outcome = TransientPOSIXRetry.retryTransient(sleep: { sleeps.append($0) }) { 0 }
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.attempts, 1)
        XCTAssertEqual(outcome.lastErrno, 0)
        XCTAssertTrue(sleeps.isEmpty)
    }

    func testRecoversFromTransientInterruptAndBusyErrors() {
        var sleeps: [UInt64] = []
        var calls = 0
        let sequence: [Int32] = [EINTR, EBUSY, EAGAIN]
        let outcome = TransientPOSIXRetry.retryTransient(
            maxAttempts: 5,
            baseDelayNanoseconds: 1_000_000,
            sleep: { sleeps.append($0) }
        ) {
            calls += 1
            if calls <= sequence.count {
                errno = sequence[calls - 1]
                return -1
            }
            return 0
        }
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.attempts, 4)
        XCTAssertEqual(outcome.lastErrno, 0)
        // EINTR retries immediately; EBUSY (attempt 2) and EAGAIN (attempt 3) sleep with bounded backoff.
        XCTAssertEqual(sleeps.count, 2)
        XCTAssertEqual(sleeps[0], 2_000_000)
        XCTAssertEqual(sleeps[1], 4_000_000)
    }

    func testNonRetryableErrorsFailImmediatelyWithoutSleeping() {
        for code in [EEXIST, EACCES, ENOENT, ENOSPC, ENOTEMPTY] {
            var sleeps: [UInt64] = []
            let outcome = TransientPOSIXRetry.retryTransient(sleep: { sleeps.append($0) }) {
                errno = code
                return -1
            }
            XCTAssertFalse(outcome.succeeded)
            XCTAssertEqual(outcome.attempts, 1)
            XCTAssertEqual(outcome.lastErrno, code)
            XCTAssertTrue(sleeps.isEmpty)
        }
    }

    func testMaxAttemptsExhaustionPreservesLastErrno() {
        var sleeps: [UInt64] = []
        let outcome = TransientPOSIXRetry.retryTransient(
            maxAttempts: 3,
            baseDelayNanoseconds: 500_000,
            sleep: { sleeps.append($0) }
        ) {
            errno = EBUSY
            return -1
        }
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.attempts, 3)
        XCTAssertEqual(outcome.lastErrno, EBUSY)
        XCTAssertEqual(sleeps.count, 2)
    }

    func testCancellationStopsRetriesBeforeSleeping() {
        let cancellation = OperationCancellation()
        var sleeps: [UInt64] = []
        var calls = 0
        let outcome = TransientPOSIXRetry.retryTransient(
            maxAttempts: 5,
            cancellation: cancellation,
            sleep: { sleeps.append($0) }
        ) {
            calls += 1
            cancellation.cancel()
            errno = EBUSY
            return -1
        }
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.attempts, 1)
        XCTAssertEqual(outcome.lastErrno, EBUSY)
        XCTAssertTrue(sleeps.isEmpty)
    }

    func testRetryingInterruptRecoversAndPropagatesNonInterrupt() {
        var attempts = 0
        let recovered = TransientPOSIXRetry.retryingInterrupt({ () -> Int32 in
            attempts += 1
            if attempts < 3 {
                errno = EINTR
                return -1
            }
            return 42
        }, isFailure: { $0 < 0 })
        XCTAssertEqual(recovered, 42)
        XCTAssertEqual(attempts, 3)

        var failureAttempts = 0
        let failed = TransientPOSIXRetry.retryingInterrupt({ () -> Int32 in
            failureAttempts += 1
            errno = EACCES
            return -1
        }, isFailure: { $0 < 0 })
        XCTAssertEqual(failed, -1)
        XCTAssertEqual(errno, EACCES)
        XCTAssertEqual(failureAttempts, 1)
    }
}
