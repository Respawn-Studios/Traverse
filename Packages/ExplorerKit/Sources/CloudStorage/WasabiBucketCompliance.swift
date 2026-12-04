import Foundation

@_spi(ApplicationOwnership)
public enum WasabiBucketComplianceFailure: Error, Equatable, Sendable {
    case unavailable, notReported

    public var userMessage: String {
        switch self {
        case .unavailable: "Open the root of a connected Wasabi bucket to check its Compliance policy."
        case .notReported: "Wasabi did not report a Compliance policy for this bucket."
        }
    }
}

@_spi(ApplicationOwnership)
public struct WasabiBucketCompliance: Equatable, Sendable {
    public enum Status: String, Equatable, Sendable { case enabled, disabled }
    public enum LockTime: Equatable, Sendable { case off, immediate, date(Date) }

    public let status: Status
    public let isLocked: Bool?
    public let lockTime: LockTime?
    public let retentionDays: Int?
    public let conditionalHold: Bool?
    public let deletesAfterRetention: Bool?

    static let maximumBytes = 4 << 10

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let parser = Parser()
        try S3Listing.parseXML(data, projecting: parser)
        let values = parser.values
        guard parser.finished, let status = values["Status"].flatMap(Status.init(rawValue:)) else {
            throw S3Failure.unexpectedReply
        }
        let retentionDays: Int?
        if let days = values["RetentionDays"] {
            guard days.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int32(days) else {
                throw S3Failure.unexpectedReply
            }
            retentionDays = Int(number)
        } else { retentionDays = nil }
        let lockTime: LockTime?
        switch values["LockTime"] {
        case nil: lockTime = nil
        case "off": lockTime = .off
        case "now": lockTime = .immediate
        case let value?:
            guard let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                ?? (try? Date.ISO8601FormatStyle().parse(value)) else { throw S3Failure.unexpectedReply }
            lockTime = .date(date)
        }
        return try .init(status: status, isLocked: reportedBoolean(values["IsLocked"]), lockTime: lockTime,
            retentionDays: retentionDays, conditionalHold: reportedBoolean(values["ConditionalHold"]),
            deletesAfterRetention: reportedBoolean(values["DeleteAfterRetention"]))
    }

    private static func reportedBoolean(_ value: String?) throws -> Bool? {
        switch value {
        case "true": true
        case "false": false
        case nil: nil
        default: throw S3Failure.unexpectedReply
        }
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private static let root = "BucketComplianceConfiguration"
        private static let allowed = Set(["Status", "IsLocked", "LockTime", "RetentionDays", "ConditionalHold", "DeleteAfterRetention"])
        private var namespace: String?
        private var insideRoot = false
        private var field: String?
        private var text = ""
        private(set) var values: [String: String] = [:]
        private(set) var finished = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !finished, field == nil, attributes.isEmpty else { parser.abortParsing(); return }
            let incoming = namespaceURI ?? ""
            if !insideRoot {
                guard name == Self.root, incoming.isEmpty || incoming == S3Listing.namespace
                else { parser.abortParsing(); return }
                insideRoot = true
                namespace = incoming
            } else {
                guard incoming == namespace, Self.allowed.contains(name), values[name] == nil
                else { parser.abortParsing(); return }
                field = name
                text = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            if field != nil {
                guard text.utf8.count + value.utf8.count <= 64 else { parser.abortParsing(); return }
                text += value
            } else if !value.utf8.allSatisfy({ [9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if let field {
                guard name == field else { parser.abortParsing(); return }
                values[field] = text.trimmingCharacters(in: .whitespacesAndNewlines)
                self.field = nil
            } else {
                guard name == Self.root, insideRoot else { parser.abortParsing(); return }
                insideRoot = false
                finished = true
            }
        }
    }
}
