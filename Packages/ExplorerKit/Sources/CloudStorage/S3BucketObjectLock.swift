import Foundation

@_spi(ApplicationOwnership)
public struct S3BucketObjectLock: Equatable, Sendable {
    public enum Period: Equatable, Sendable { case days(Int), years(Int) }

    public struct Retention: Equatable, Sendable {
        public let mode: S3ObjectLockStatus.Mode
        public let period: Period
    }

    public let defaultRetention: Retention?
    public let defaultEventHold: Period?

    static let maximumBytes = 4 << 10

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let trace = Parser()
        try S3Listing.parseXML(data, projecting: trace)
        let root = ["ObjectLockConfiguration"], defaults = root + ["Rule", "DefaultRetention"]
        guard trace.finished, trace.values[root + ["ObjectLockEnabled"]] == "Enabled" else { throw S3Failure.unexpectedReply }
        let mode = trace.values[defaults + ["Mode"]]
        let days = trace.values[defaults + ["Days"]], years = trace.values[defaults + ["Years"]]
        let retention: Retention?
        if mode == nil, days == nil, years == nil { retention = nil }
        else {
            guard let mode = mode.flatMap(S3ObjectLockStatus.Mode.init(rawValue:)),
                  let period = period(days, years, limits: (Int(Int32.max), Int(Int32.max))) else {
                throw S3Failure.unexpectedReply
            }
            retention = .init(mode: mode, period: period)
        }
        let event = defaults + ["DefaultEventHold"]
        let eventHold = period(trace.values[event + ["Days"]], trace.values[event + ["Years"]], limits: (36_500, 100))
        if trace.seen.contains(event), eventHold == nil { throw S3Failure.unexpectedReply }
        return .init(defaultRetention: retention, defaultEventHold: eventHold)
    }

    private static func period(_ days: String?, _ years: String?, limits: (days: Int, years: Int)) -> Period? {
        func count(_ text: String, through maximum: Int) -> Int? {
            guard text.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(text), (1...maximum).contains(number) else { return nil }
            return number
        }
        if years == nil, let days { return count(days, through: limits.days).map(Period.days) }
        if days == nil, let years { return count(years, through: limits.years).map(Period.years) }
        return nil
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private static let structure: [String: Set<String>] = [
            "ObjectLockConfiguration": ["ObjectLockEnabled", "Rule"],
            "Rule": ["DefaultRetention"],
            "DefaultRetention": ["Mode", "Days", "Years", "DefaultEventHold"],
            "DefaultEventHold": ["Days", "Years"],
        ]
        private var namespace: String?
        private var stack: [String] = []
        private var text = ""
        private(set) var seen: Set<[String]> = []
        private(set) var values: [[String]: String] = [:]
        private(set) var finished = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !finished, attributes.isEmpty else { parser.abortParsing(); return }
            if let parent = stack.last {
                guard namespaceURI == namespace, Self.structure[parent]?.contains(name) == true else { parser.abortParsing(); return }
            } else {
                guard name == "ObjectLockConfiguration", (namespaceURI ?? "").isEmpty || namespaceURI == S3Listing.namespace
                else { parser.abortParsing(); return }
                namespace = namespaceURI
            }
            stack.append(name)
            guard seen.insert(stack).inserted else { parser.abortParsing(); return }
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            if let node = stack.last, Self.structure[node] == nil {
                guard text.utf8.count + value.utf8.count <= 48 else { parser.abortParsing(); return }
                text += value
            } else if !value.utf8.allSatisfy({ [9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard stack.last == name else { parser.abortParsing(); return }
            if Self.structure[name] == nil { values[stack] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            stack.removeLast()
            if stack.isEmpty { finished = true }
        }
    }
}
