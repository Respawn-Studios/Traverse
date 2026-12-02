import Foundation

@_spi(ApplicationOwnership)
public struct S3BucketLifecycle: Equatable, Sendable {
    public enum Action: String, CaseIterable, Sendable {
        case expireCurrent = "Expire current objects"
        case transitionCurrent = "Transition current objects"
        case expireEarlier = "Expire earlier versions"
        case transitionEarlier = "Transition earlier versions"
        case deleteMarkers = "Remove expired delete markers"
        case abortMultipart = "Cancel incomplete multipart uploads"
    }

    public let enabledRules: Int
    public let disabledRules: Int
    public let filteredRules: Int
    private let actions: [Action: Int]

    public func enabledRules(with action: Action) -> Int { actions[action, default: 0] }

    static let maximumBytes = 512 << 10

    static func decode(_ data: Data) throws -> Self {
        let projection = Parser()
        try S3Listing.parseXML(data, projecting: projection)
        guard projection.finished else { throw S3Failure.unexpectedReply }
        return .init(enabledRules: projection.enabled, disabledRules: projection.disabled,
                     filteredRules: projection.filtered, actions: projection.actions)
    }

    // Keep only per-rule categories. Rule names, prefixes and tag values can
    // contain private data and do not leave the metadata reader.
    private final class Parser: NSObject, XMLParserDelegate {
        private static let root = "LifecycleConfiguration"
        private static let structuralFields: Set<String> = ["ID", "Status", "Prefix", "Filter"]
        private static let actionFields: [String: Set<String>] = [
            "Expiration": ["Days", "Date", "ExpiredObjectDeleteMarker"],
            "Transition": ["Days", "Date", "StorageClass"],
            "NoncurrentVersionExpiration": ["NoncurrentDays", "NewerNoncurrentVersions"],
            "NoncurrentVersionTransition": ["NoncurrentDays", "NewerNoncurrentVersions", "StorageClass"],
            "AbortIncompleteMultipartUpload": ["DaysAfterInitiation"],
        ]
        private static let filterFields: Set<String> = ["Prefix", "Tag", "ObjectSizeGreaterThan", "ObjectSizeLessThan"]

        private var stack: [String] = []
        private var namespace: String?
        private var fields: Set<String> = []
        private var actionValues: [String: String] = [:]
        private var isEnabled: Bool?
        private var isFiltered = false
        private var filterType: String?
        private var conjunction: Set<String> = []
        private var tagFields: Set<String> = []
        private var ruleActions: Set<Action> = []
        private var text = ""
        private(set) var enabled = 0, disabled = 0, filtered = 0
        private(set) var actions: [Action: Int] = [:]
        private(set) var finished = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let uri = namespaceURI ?? ""
            guard !finished, attributes.isEmpty, uri.isEmpty || uri == S3Listing.namespace,
                  uri == (namespace ?? uri) else { parser.abortParsing(); return }
            switch stack.last {
            case nil:
                guard name == Self.root else { parser.abortParsing(); return }
                namespace = uri
            case Self.root:
                guard name == "Rule", enabled + disabled < 1_000 else { parser.abortParsing(); return }
            case "Rule":
                guard Self.structuralFields.contains(name) || Self.actionFields[name] != nil,
                      fields.insert(name).inserted || ["Transition", "NoncurrentVersionTransition"].contains(name)
                else { parser.abortParsing(); return }
            case "Filter":
                guard filterType == nil, name == "And" || Self.filterFields.contains(name)
                else { parser.abortParsing(); return }
                filterType = name
            case "And":
                guard Self.filterFields.contains(name), conjunction.insert(name).inserted || name == "Tag"
                else { parser.abortParsing(); return }
            case "Tag":
                guard ["Key", "Value"].contains(name), tagFields.insert(name).inserted
                else { parser.abortParsing(); return }
            case let parent?:
                guard Self.actionFields[parent]?.contains(name) == true, actionValues[name] == nil
                else { parser.abortParsing(); return }
            }
            stack.append(name)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            let parent = stack.dropLast().last
            if stack.last == "Status" || stack.last == "ObjectSizeGreaterThan" || stack.last == "ObjectSizeLessThan"
                || parent.map({ Self.actionFields[$0] != nil }) == true {
                guard text.utf8.count + value.utf8.count <= 128 else { parser.abortParsing(); return }
                text += value
            } else if stack.last == "Prefix" {
                isFiltered = isFiltered || !value.isEmpty
            } else if !["ID", "Key", "Value"].contains(stack.last ?? ""),
                      value.utf8.contains(where: { ![9, 10, 13, 32].contains($0) }) {
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard stack.popLast() == name else { parser.abortParsing(); return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            if let parent = stack.last, Self.actionFields[parent]?.contains(name) == true {
                actionValues[name] = value
            } else if Self.actionFields[name] != nil {
                guard let action = action(named: name) else { parser.abortParsing(); return }
                ruleActions.insert(action)
                actionValues.removeAll(keepingCapacity: true)
            } else {
                switch name {
                case "Status":
                    switch value {
                    case "Enabled": isEnabled = true
                    case "Disabled": isEnabled = false
                    default: parser.abortParsing()
                    }
                case "Tag":
                    guard tagFields == ["Key", "Value"] else { parser.abortParsing(); return }
                    tagFields.removeAll(keepingCapacity: true)
                    isFiltered = true
                case "ObjectSizeGreaterThan", "ObjectSizeLessThan":
                    guard UInt64(value) != nil, value.utf8.allSatisfy({ (48...57).contains($0) })
                    else { parser.abortParsing(); return }
                    isFiltered = true
                case "Rule":
                    guard let isEnabled, !ruleActions.isEmpty,
                          !fields.contains("Prefix") || !fields.contains("Filter") else { parser.abortParsing(); return }
                    if isEnabled {
                        enabled += 1
                        if isFiltered { filtered += 1 }
                        for action in ruleActions { actions[action, default: 0] += 1 }
                    } else { disabled += 1 }
                    self.isEnabled = nil
                    isFiltered = false
                    filterType = nil
                    conjunction.removeAll(keepingCapacity: true)
                    fields.removeAll(keepingCapacity: true)
                    ruleActions.removeAll(keepingCapacity: true)
                case Self.root: finished = true
                default: break
                }
            }
        }

        private func action(named name: String) -> Action? {
            func days(_ key: String, minimum: Int = 1) -> Bool {
                guard let raw = actionValues[key], !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int32(raw) else { return false }
                return value >= minimum
            }
            func hasDate() -> Bool {
                guard let date = actionValues["Date"], (20...32).contains(date.utf8.count), date.hasSuffix("Z") else { return false }
                return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(date)) != nil
                    || (try? Date.ISO8601FormatStyle().parse(date)) != nil
            }
            let hasClass = actionValues["StorageClass"]?.isEmpty == false
            switch name {
            case "Expiration" where actionValues.count == 1:
                if days("Days") || hasDate() { return .expireCurrent }
                if actionValues["ExpiredObjectDeleteMarker"] == "true" { return .deleteMarkers }
                return nil
            case "Transition" where actionValues.count == 2 && hasClass:
                return days("Days", minimum: 0) || hasDate() ? .transitionCurrent : nil
            case "NoncurrentVersionExpiration":
                return days("NoncurrentDays") ? .expireEarlier : nil
            case "NoncurrentVersionTransition":
                return days("NoncurrentDays") && hasClass ? .transitionEarlier : nil
            case "AbortIncompleteMultipartUpload":
                return days("DaysAfterInitiation") ? .abortMultipart : nil
            default: return nil
            }
        }
    }
}
