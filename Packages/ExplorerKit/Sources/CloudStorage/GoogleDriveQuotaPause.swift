import Foundation

/// Back off across every pane sharing this connection. Each new request is
/// still user-owned. The pause never schedules a retry or records credentials.
final class GoogleDriveQuotaPause: @unchecked Sendable {
    private let lock = NSLock()
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var deadline: ContinuousClock.Instant?
    private var failures = 0

    init(monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.monotonicNow = monotonicNow
    }

    func requireAvailable() throws {
        try lock.withLock {
            let now = monotonicNow()
            if let deadline, deadline > now {
                throw GoogleDriveFailure.rateLimitedFor(seconds: Self.secondsRemaining(from: now, through: deadline))
            }
        }
    }

    func recordLimit(retryAfter: String?) -> GoogleDriveFailure {
        let advertised = Self.retrySeconds(retryAfter, now: .now)
        return lock.withLock {
            let now = monotonicNow()
            let current = deadline.flatMap { $0 > now ? $0 : nil }
            if current == nil { failures = min(failures + 1, 6) }
            let fallback = 1 << max(0, failures - 1)
            let end = max(current ?? now, now.advanced(by: .seconds(max(advertised ?? 0, fallback))))
            deadline = end
            if advertised == nil, current == nil, failures == 1 { return .rateLimited }
            return .rateLimitedFor(seconds: Self.secondsRemaining(from: now, through: end))
        }
    }

    func recordSuccess() {
        lock.withLock {
            // A response to a request already in flight cannot shorten a pause.
            if let deadline, deadline <= monotonicNow() {
                self.deadline = nil
                failures = 0
            }
        }
    }

    private static func secondsRemaining(from start: ContinuousClock.Instant, through end: ContinuousClock.Instant) -> Int {
        let remaining = start.duration(to: end).components
        return Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
    }

    static func retrySeconds(_ header: String?, now: Date) -> Int? {
        guard let header, header.utf8.count <= 64 else { return nil }
        let text = header.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if text.utf8.allSatisfy({ (48...57).contains($0) }) {
            return Int32(text).map(Int.init)
        }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"] {
            parser.dateFormat = format
            guard let date = parser.date(from: text) else { continue }
            return Int(max(0, min(Double(Int32.max), date.timeIntervalSince(now))).rounded(.up))
        }
        return nil
    }
}
