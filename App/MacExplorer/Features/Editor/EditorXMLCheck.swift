import ExplorerCore
import FileOperations
import Foundation

/// Full document syntax for the in-memory draft. No file URL, entity
/// definitions, validation schema or external resources enter the parser.
enum EditorXMLCheck {
    static let maximumBytes = 1 << 20
    private static let propertyListExtensions: Set<String> = ["plist", "entitlements", "stringsdict", "xcprivacy"]
    private static let applePropertyListDeclaration = try? NSRegularExpression(
        pattern: #"<!DOCTYPE\s+plist\s+PUBLIC\s+(["'])-//Apple(?: Computer)?//DTD PLIST 1\.0//EN\1\s+(["'])https?://www\.apple\.com/DTDs/PropertyList-1\.0\.dtd\2\s*>"#)
    private static let propertyListErrorLine = try? NSRegularExpression(pattern: #"(?:at|on) line ([0-9]{1,6})(?=\s|$)"#)

    static func isPropertyListName(_ name: String) -> Bool {
        propertyListExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func check(_ text: String, propertyList: Bool = false, processingNamespaces: Bool = false,
                      encoding: TextDocumentFormat.Encoding = .utf8) throws -> EditorDiagnosticCheck {
        let utf32 = encoding == .utf32LittleEndian || encoding == .utf32BigEndian
        let withinWideLimit = utf32 ? text.unicodeScalars.count < maximumBytes / 4 : text.utf16.count < maximumBytes / 2
        guard text.utf8.count <= maximumBytes, encoding == .utf8 || withinWideLimit else {
            return .unavailable("Check an XML document of 1 MiB or less.")
        }
        try Task.checkCancellation()
        let serializedEncoding: String.Encoding = switch encoding {
        case .utf8: .utf8
        case .utf16LittleEndian: .utf16LittleEndian
        case .utf16BigEndian: .utf16BigEndian
        case .utf32LittleEndian: .utf32LittleEndian
        case .utf32BigEndian: .utf32BigEndian
        }
        guard let parser = LocalXMLParser.makeParser(for: text, encoding: serializedEncoding) else {
            let name = encoding == .utf8 ? "UTF-8" : (utf32 ? "UTF-32" : "UTF-16")
            return .unavailable("Check that the XML declaration is valid and matches this \(name) draft.")
        }
        parser.shouldProcessNamespaces = processingNamespaces
        var valueText = text
        if let declaration = try EditorMarkupSyntax.documentType(in: text) {
            guard propertyList else {
                return .unavailable("This XML declares a document type. Use Check XML Tags to review element pairs without loading the DTD.")
            }
            guard applePropertyListDeclaration?.firstMatch(in: text, range: declaration)?.range == declaration else {
                return .unavailable("Check Property List supports the standard Apple document type declaration or a draft without one.")
            }
            // Preserve the original line numbers for the native value reader.
            let source = text as NSString
            let whitespace = source.substring(with: declaration).utf16.map { unit in unit == 10 || unit == 13 ? unit : 32 }
            valueText = source.replacingCharacters(in: declaration, with: String(decoding: whitespace, as: UTF16.self))
            guard try EditorMarkupSyntax.documentType(in: valueText) == nil else {
                return .unavailable("Keep at most one standard Apple property list declaration.")
            }
        }
        let observation = Observation(checksPropertyList: propertyList)
        parser.delegate = observation
        let parsed = parser.parse()
        try Task.checkCancellation()
        if observation.overLimit { return .unavailable("This XML has too many elements to check.") }
        if observation.hasUnboundElementPrefix { return .unavailable("Declare the namespace prefix used by this XML element.") }
        if parsed, observation.error == nil {
            if propertyList {
                return try checkPropertyListValues(valueText, in: text, encoding: serializedEncoding, observation: observation)
            }
            return .checked(issues: [], moreIssues: false)
        }
        let reported = observation.error ?? .init(line: parser.lineNumber, column: parser.columnNumber, code: nil)
        return problem(in: text, line: reported.line, column: reported.column, message: message(for: reported.code))
    }

    private static func checkPropertyListValues(_ values: String, in text: String, encoding: String.Encoding,
                                                observation: Observation) throws -> EditorDiagnosticCheck {
        let root = observation.root
        guard let root, root.name == "plist", root.version == "1.0", !root.hasDefaultNamespace else {
            return problem(in: text, line: root?.line ?? 1, column: 1,
                           message: "Use a <plist version=\"1.0\"> root around a single value.")
        }
        if !observation.repeatedKeys.isEmpty {
            let lines = EditorLineIndex(text), source = text as NSString
            let issues = observation.repeatedKeys.map { key in
                diagnostic(in: source, lines: lines, line: key.line, column: key.column,
                    message: "This dictionary already has a key with this name.")
            }
            return .checked(issues: issues, moreIssues: observation.hasMoreRepeatedKeys)
        }
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let bytes = LocalXMLParser.draftBytes(for: values, encoding: encoding) else {
            return .unavailable("Check the property list’s XML declaration and file encoding.")
        }
        do {
            _ = try PropertyListSerialization.propertyList(from: bytes, options: [], format: &format)
            try Task.checkCancellation()
            guard format == .xml else { return .unavailable("Check Property List needs an XML property list.") }
            return .checked(issues: [], moreIssues: false)
        } catch is CancellationError { throw CancellationError() }
        catch {
            let reason = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? ""
            let source = reason as NSString
            let match = propertyListErrorLine?.matches(in: reason, range: .init(location: 0, length: source.length)).last
            guard let line = match.flatMap({ Int(source.substring(with: $0.range(at: 1))) }) else {
                return .unavailable("macOS could not read one of the property-list values. Check the keys and value types.")
            }
            let message: String
            if reason.hasPrefix("Value missing for key") { message = "Add a value after each dictionary key." }
            else if reason.contains(" in <integer>") { message = "Use a valid integer value." }
            else if reason.hasPrefix("Encountered unknown tag") { message = "Use a supported property-list value element here." }
            else { message = "macOS could not read this property-list value." }
            return problem(in: text, line: line, column: 1, message: message)
        }
    }

    private static func problem(in text: String, line wanted: Int, column reportedColumn: Int, message: String) -> EditorDiagnosticCheck {
        .checked(issues: [diagnostic(in: text as NSString, lines: EditorLineIndex(text), line: wanted,
            column: reportedColumn, message: message)], moreIssues: false)
    }

    private static func diagnostic(in text: NSString, lines: EditorLineIndex, line wanted: Int,
                                   column reportedColumn: Int, message: String) -> EditorDiagnostic {
        let line = min(max(1, wanted), lines.starts.count)
        let start = lines.starts[line - 1]
        let record = lines.contentRange(at: line - 1).map { text.substring(with: $0) } ?? ""
        // Foundation reports a text column in its parsed Unicode line. Clamp
        // end-of-input reports before mapping the position to AppKit's UTF-16.
        let column = min(max(reportedColumn, 1) - 1, record.unicodeScalars.count)
        let units = String(record.unicodeScalars.prefix(column)).utf16.count
        return EditorDiagnostic(offset: start + units, line: line, column: units + 1,
            message: message, marksPreviousCharacter: units > 0 && units == record.utf16.count)
    }

    private static func message(for code: XMLParser.ErrorCode?) -> String {
        switch code {
        case .attributeNotStartedError, .attributeNotFinishedError, .attributeHasNoValueError:
            "Give this attribute a quoted value."
        case .attributeRedefinedError: "The same attribute appears more than once on this element."
        case .tagNameMismatchError: "This closing tag does not match its opening tag."
        case .undeclaredEntityError: "This entity name is not defined in the XML draft."
        case .commentNotFinishedError, .commentContainsDoubleHyphenError: "Check the start and end of this XML comment."
        case .prematureDocumentEndError, .extraContentError, .notWellBalancedError:
            "Check that this document has one root element and that every element closes."
        default: "The XML parser could not read this part of the draft."
        }
    }

    private final class Observation: NSObject, XMLParserDelegate {
        private struct DictionaryScope { let depth: Int; var keys = Set<Data>() }
        private struct Key {
            let depth: Int
            let line: Int, column: Int
            var spelling = Data()
        }
        struct Root { let name: String; let version: String?; let hasDefaultNamespace: Bool; let line: Int }
        struct Finding {
            let line: Int, column: Int
            let code: XMLParser.ErrorCode?
        }
        var error: Finding?
        var overLimit = false
        var hasUnboundElementPrefix = false
        private(set) var root: Root?
        private(set) var repeatedKeys: [(line: Int, column: Int)] = []
        private(set) var hasMoreRepeatedKeys = false
        private var elements = 0
        private let checksPropertyList: Bool
        private var depth = 0
        private var dictionaries: [DictionaryScope] = []
        private var key: Key?

        init(checksPropertyList: Bool) { self.checksPropertyList = checksPropertyList }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes attributeDict: [String: String]) {
            if parser.shouldProcessNamespaces, qualifiedName?.contains(":") == true, namespaceURI?.isEmpty != false {
                hasUnboundElementPrefix = true
                parser.abortParsing()
                return
            }
            elements += 1
            if elements == 1 {
                root = .init(name: elementName, version: attributeDict["version"],
                    hasDefaultNamespace: namespaceURI?.isEmpty == false || attributeDict["xmlns"]?.isEmpty == false,
                    line: parser.lineNumber)
            }
            overLimit = elements > 65_536
            if overLimit || Task.isCancelled { parser.abortParsing(); return }
            guard checksPropertyList else { return }
            depth += 1
            if elementName == "dict" { dictionaries.append(.init(depth: depth)) }
            else if elementName == "key", let parent = dictionaries.last, parent.depth + 1 == depth, key == nil {
                key = .init(depth: depth, line: parser.lineNumber, column: parser.columnNumber)
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if key?.depth == depth { key?.spelling.append(contentsOf: string.utf8) }
        }

        func parser(_ parser: XMLParser, foundIgnorableWhitespace whitespace: String) {
            if key?.depth == depth { key?.spelling.append(contentsOf: whitespace.utf8) }
        }

        func parser(_ parser: XMLParser, foundCDATA bytes: Data) {
            if key?.depth == depth { key?.spelling.append(bytes) }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            guard checksPropertyList else { return }
            if let key, key.depth == depth, let parent = dictionaries.indices.last, dictionaries[parent].depth + 1 == depth {
                if !dictionaries[parent].keys.insert(key.spelling).inserted {
                    if repeatedKeys.count < 32 { repeatedKeys.append((key.line, key.column)) }
                    else { hasMoreRepeatedKeys = true }
                }
                self.key = nil
            }
            if dictionaries.last?.depth == depth { dictionaries.removeLast() }
            depth -= 1
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
            if error == nil {
                error = .init(line: parser.lineNumber, column: parser.columnNumber,
                              code: XMLParser.ErrorCode(rawValue: (parseError as NSError).code))
            }
        }
    }
}
