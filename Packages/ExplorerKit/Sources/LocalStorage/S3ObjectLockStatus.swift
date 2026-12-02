import Foundation

/// Protection and lifecycle metadata reported for one checked Amazon S3 object version.
/// A missing field can reflect availability or permissions.
@_spi(ApplicationOwnership)
public struct S3ObjectLockStatus: Equatable, Sendable {
    public enum Mode: String, Sendable { case governance = "GOVERNANCE", compliance = "COMPLIANCE" }
    public enum Hold: String, Sendable { case on = "ON", off = "OFF" }
    public enum EventHoldDuration: Equatable, Sendable { case days(Int), years(Int) }
    public enum Replication: Equatable, Sendable { case pending, completed, failed, replica }

    public let mode: Mode?
    public let retainUntil: Date?
    public let legalHold: Hold?
    public let eventHold: Hold?
    public let eventHoldDuration: EventHoldDuration?
    public let lifecycleExpiry: Date?
    public let replication: Replication?

    private static let modeHeader = "x-amz-object-lock-mode"
    private static let dateHeader = "x-amz-object-lock-retain-until-date"
    private static let legalHeader = "x-amz-object-lock-legal-hold"
    private static let eventHeader = "x-amz-object-lock-event-hold"
    private static let daysHeader = "x-amz-object-lock-event-hold-duration-days"
    private static let yearsHeader = "x-amz-object-lock-event-hold-duration-years"
    private static let expiryHeader = "x-amz-expiration"
    private static let replicationHeader = "x-amz-replication-status"
    static let replyHeaders = [modeHeader, dateHeader, legalHeader, eventHeader, daysHeader, yearsHeader, expiryHeader, replicationHeader]

    init(headers: [String: String]) {
        mode = headers[Self.modeHeader].flatMap(Mode.init(rawValue:))
        retainUntil = headers[Self.dateHeader].flatMap { wire in
            guard (20...32).contains(wire.utf8.count), wire.hasSuffix("Z") else { return nil }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(wire))
                ?? (try? Date.ISO8601FormatStyle().parse(wire))
        }
        legalHold = headers[Self.legalHeader].flatMap(Hold.init(rawValue:))
        eventHold = headers[Self.eventHeader].flatMap(Hold.init(rawValue:))
        let days = headers[Self.daysHeader], years = headers[Self.yearsHeader]
        eventHoldDuration = if eventHold != .on { nil }
            else if years == nil, let count = Self.duration(days, limit: 36_500) { .days(count) }
            else if days == nil, let count = Self.duration(years, limit: 100) { .years(count) }
            else { nil }
        lifecycleExpiry = headers[Self.expiryHeader].flatMap(Self.expirationDate)
        replication = switch headers[Self.replicationHeader] {
        case "PENDING": .pending
        case "COMPLETE", "COMPLETED": .completed
        case "FAILED": .failed
        case "REPLICA": .replica
        default: nil
        }
    }

    private static func expirationDate(_ value: String) -> Date? {
        guard value.utf8.count <= 1_600,
              value.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let fields = value.split(separator: "\"", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[4].isEmpty, fields[2].first == "," else { return nil }
        let first = fields[0], second = fields[2].dropFirst().drop(while: { $0 == " " })
        if first == "expiry-date=", second == "rule-id=", !fields[3].isEmpty {
            return S3HTTPDate.parse(fields[1])
        }
        if first == "rule-id=", second == "expiry-date=", !fields[1].isEmpty {
            return S3HTTPDate.parse(fields[3])
        }
        return nil
    }

    private static func duration(_ value: String?, limit: Int) -> Int? {
        guard let value, (1...5).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
              let count = Int(value), (1...limit).contains(count) else { return nil }
        return count
    }
}

enum S3HTTPDate {
    static func parse(_ wire: Substring) -> Date? {
        guard wire.utf8.count == 29 else { return nil }
        let reader = DateFormatter()
        reader.locale = Locale(identifier: "en_US_POSIX")
        reader.timeZone = TimeZone(secondsFromGMT: 0)
        reader.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = reader.date(from: String(wire)), reader.string(from: date) == wire else { return nil }
        return date
    }
}
