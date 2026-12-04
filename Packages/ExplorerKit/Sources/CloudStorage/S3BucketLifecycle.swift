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

    static func decode(_ data: Data, backblaze: Bool = false) throws -> Self {
        let projection = Parser(backblaze: backblaze)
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
        private static let s3ActionFields: [String: Set<String>] = [
            "Expiration": ["Days", "Date", "ExpiredObjectDeleteMarker"],
            "Transition": ["Days", "Date", "StorageClass"],
            "NoncurrentVersionExpiration": ["NoncurrentDays", "NewerNoncurrentVersions"],
            "NoncurrentVersionTransition": ["NoncurrentDays", "NewerNoncurrentVersions", "StorageClass"],
            "AbortIncompleteMultipartUpload": ["DaysAfterInitiation"],
        ]
        private static let backblazeActionFields: [String: Set<String>] = [
            "Expiration": ["Days", "ExpiredObjectDeleteMarker"],
            "NoncurrentVersionExpiration": ["NoncurrentDays"],
            "AbortIncompleteMultipartUpload": ["DaysAfterInitiation"],
        ]
        private static let filterFields: Set<String> = ["Prefix", "Tag", "ObjectSizeGreaterThan", "ObjectSizeLessThan"]

        private let backblaze: Bool
        private let actionFields: [String: Set<String>]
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

        init(backblaze: Bool) {
            self.backblaze = backblaze
            self.actionFields = backblaze ? Self.backblazeActionFields : Self.s3ActionFields
        }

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
                guard Self.structuralFields.contains(name) || actionFields[name] != nil,
                      !backblaze || name != "Prefix",
                      fields.insert(name).inserted || ["Transition", "NoncurrentVersionTransition"].contains(name)
                else { parser.abortParsing(); return }
            case "Filter":
                guard filterType == nil, name == "And" || Self.filterFields.contains(name), !backblaze || name == "Prefix"
                else { parser.abortParsing(); return }
                filterType = name
            case "And":
                guard Self.filterFields.contains(name), conjunction.insert(name).inserted || name == "Tag"
                else { parser.abortParsing(); return }
            case "Tag":
                guard ["Key", "Value"].contains(name), tagFields.insert(name).inserted
                else { parser.abortParsing(); return }
            case let parent?:
                guard actionFields[parent]?.contains(name) == true, actionValues[name] == nil
                else { parser.abortParsing(); return }
            }
            stack.append(name)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            let parent = stack.dropLast().last
            if stack.last == "Status" || stack.last == "ObjectSizeGreaterThan" || stack.last == "ObjectSizeLessThan"
                || parent.map({ actionFields[$0] != nil }) == true {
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
            if let parent = stack.last, actionFields[parent]?.contains(name) == true {
                actionValues[name] = value
            } else if actionFields[name] != nil {
                guard let action = action(named: name) else { parser.abortParsing(); return }
                ruleActions.insert(action)
                actionValues.removeAll(keepingCapacity: true)
            } else {
                switch name {
                case "Status":
                    switch value {
                    case "Enabled": isEnabled = true
                    case "Disabled" where !backblaze: isEnabled = false
                    default: parser.abortParsing()
                    }
                case "Filter":
                    if backblaze, filterType != "Prefix" { parser.abortParsing() }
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

@_spi(ApplicationOwnership)
public enum BackblazeBucketLifecycle: Equatable, Sendable {
    public struct Rules: Equatable, Sendable {
        public let reportedRules: Int
        public let prefixFilteredRules: Int
        public let hideCurrent: Int
        public let deleteEarlier: Int
        public let removeOrphanMarkers: Int
        public let abortIncompleteUploads: Int
    }

    case configured(Rules), unconfigured, unavailable

    static func decode(_ reply: BoundedProviderHTTPS.Reply, bucket: String) throws -> Self {
        switch reply.status {
        case 200:
            let rules = try S3BucketLifecycle.decode(reply.body, backblaze: true)
            guard rules.enabledRules > 0 else { return .unavailable }
            return .configured(.init(reportedRules: rules.enabledRules, prefixFilteredRules: rules.filteredRules,
                hideCurrent: rules.enabledRules(with: .expireCurrent), deleteEarlier: rules.enabledRules(with: .expireEarlier),
                removeOrphanMarkers: rules.enabledRules(with: .deleteMarkers), abortIncompleteUploads: rules.enabledRules(with: .abortMultipart)))
        case 404:
            guard reply.body.count <= 8 << 10 else { return .unavailable }
            let absence = Absence()
            try S3Listing.parseXML(reply.body, projecting: absence)
            return absence.matches(bucket: bucket) ? .unconfigured : .unavailable
        default:
            return .unavailable
        }
    }

    private final class Absence: NSObject, XMLParserDelegate {
        private static let fields: Set<String> = ["Code", "Message", "RequestId", "HostId", "BucketName", "Resource"]
        private var namespace: String?
        private var stack: [String] = []
        private var seen: Set<String> = []
        private var text = ""
        private var code: String?
        private var bucketName: String?
        private var resource: String?
        private var finished = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let uri = namespaceURI ?? ""
            guard !finished, attributes.isEmpty, uri.isEmpty || uri == S3Listing.namespace,
                  uri == (namespace ?? uri) else { parser.abortParsing(); return }
            if stack.isEmpty {
                guard name == "Error" else { parser.abortParsing(); return }
                namespace = uri
            } else {
                guard stack == ["Error"], Self.fields.contains(name), seen.insert(name).inserted
                else { parser.abortParsing(); return }
            }
            stack.append(name)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            switch stack.last {
            case "Code", "BucketName", "Resource": text += value
            case "Error", nil:
                if !value.allSatisfy(\.isWhitespace) { parser.abortParsing() }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard stack.popLast() == name else { parser.abortParsing(); return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "Code": code = value
            case "BucketName": bucketName = value
            case "Resource": resource = value
            case "Error": finished = true
            default: break
            }
            text = ""
        }

        func matches(bucket: String) -> Bool {
            finished && code == "NoSuchLifecycleConfiguration"
                && bucketName.map({ $0 == bucket }) != false
                && resource.map({ ["/" + bucket, "/" + bucket + "/"].contains($0) }) != false
        }
    }
}
