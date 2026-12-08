import Darwin
import Foundation

/// Bounded retry helpers for strictly safe POSIX calls (atomic `RENAME_EXCL`,
/// read-only `fstat`/`fstatat`, and verified-empty staging directory cleanup)
/// where macOS Spotlight/fsevents or signals can return transient `EINTR`,
/// `EAGAIN`, or `EBUSY` without mutating user data.
internal enum TransientPOSIXRetry {
    struct RetryOutcome: Equatable, Sendable {
        let succeeded: Bool
        let attempts: Int
        let lastErrno: Int32
    }

    static func retryingInterrupt<T>(
        maximumInterrupts: Int = 16,
        _ call: () -> T,
        isFailure: (T) -> Bool
    ) -> T {
        let limit = max(1, maximumInterrupts)
        var interrupts = 0
        while true {
            let result = call()
            if !isFailure(result) || errno != EINTR || interrupts >= limit {
                return result
            }
            interrupts += 1
        }
    }

    static func retryTransient(
        maxAttempts: Int = 5,
        baseDelayNanoseconds: UInt64 = 4_000_000,
        retryableErrors: Set<Int32> = [EINTR, EAGAIN, EBUSY],
        cancellation: OperationCancellation? = nil,
        sleep: (UInt64) -> Void = defaultSleep,
        _ operation: () -> Int32
    ) -> RetryOutcome {
        let limit = max(1, maxAttempts)
        var attempts = 0
        while attempts < limit {
            attempts += 1
            if operation() == 0 {
                return RetryOutcome(succeeded: true, attempts: attempts, lastErrno: 0)
            }
            let code = errno
            guard retryableErrors.contains(code), attempts < limit else {
                return RetryOutcome(succeeded: false, attempts: attempts, lastErrno: code)
            }
            if code == EINTR {
                if cancellation?.isCancelled == true {
                    return RetryOutcome(succeeded: false, attempts: attempts, lastErrno: code)
                }
                continue
            }
            if cancellation?.isCancelled == true {
                return RetryOutcome(succeeded: false, attempts: attempts, lastErrno: code)
            }
            let shift = UInt64(min(attempts - 1, 8))
            let delay = min(baseDelayNanoseconds << shift, 20_000_000)
            if delay > 0 {
                sleep(delay)
            }
            if cancellation?.isCancelled == true {
                return RetryOutcome(succeeded: false, attempts: attempts, lastErrno: code)
            }
        }
        return RetryOutcome(succeeded: false, attempts: attempts, lastErrno: errno)
    }

    static func defaultSleep(_ nanoseconds: UInt64) {
        var request = timespec(
            tv_sec: Int(nanoseconds / 1_000_000_000),
            tv_nsec: Int(nanoseconds % 1_000_000_000)
        )
        var remaining = timespec()
        while nanosleep(&request, &remaining) != 0 && errno == EINTR {
            request = remaining
        }
    }
}
