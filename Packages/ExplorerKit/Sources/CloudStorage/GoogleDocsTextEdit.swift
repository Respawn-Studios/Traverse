import CoreFoundation
import CryptoKit
import Foundation

/// The exact observed portion of one simple Google Doc. This value does not
/// confer a session grant or permission to submit a mutation.
struct GoogleDocsTextRevision: Sendable {
    static let maximumResponseBytes = 256 << 10
    static let maximumTextBytes = 64 << 10
    static let maximumMutationResponse = 16 << 10
    static let maximumParagraphs = 16

    let documentID: String
    let revisionID: String
    let title: String
    let tabID: String
    let tabTitle: String
    private let paragraphs: [Paragraph]
    private let projection: Data

    var text: String { paragraphs[0].text }
    var paragraphTexts: [String] { paragraphs.map(\.text) }
    var canInsertText: Bool { paragraphs.count == 1 }

    private struct Paragraph: Sendable {
        let text: String
        let start: Int
        let style: RunStyle
    }

    private enum RunStyle: Equatable, Sendable {
        case inherited, bold, italic, boldItalic

        init?(_ value: Any?) {
            guard let value else { self = .inherited; return }
            guard let style = value as? [String: Any], Set(style.keys).isSubset(of: ["bold", "italic"]),
                  style.values.allSatisfy({ Self.boolean($0) == true }) else { return nil }
            switch (style["bold"] != nil, style["italic"] != nil) {
            case (false, false): self = .inherited
            case (true, false): self = .bold
            case (false, true): self = .italic
            case (true, true): self = .boldItalic
            }
        }

        var hasBold: Bool { self == .bold || self == .boldItalic }
        var hasItalic: Bool { self == .italic || self == .boldItalic }
        var boldProjection: Any { hasBold ? true as Any : NSNull() }

        var fieldMask: String {
            switch self {
            case .inherited, .bold: "bold"
            case .italic: "italic"
            case .boldItalic: "bold,italic"
            }
        }

        var insertionStyle: [String: Bool] {
            var fields: [String: Bool] = [:]
            if hasBold { fields["bold"] = true }
            if hasItalic { fields["italic"] = true }
            return fields
        }

        func canPreserveExplicitFields(over namedStyles: Any?) -> Bool {
            guard hasItalic else { return true }
            // Docs rewrites a style matching its parent as inherited. An
            // observed explicit override must remain distinguishable afterward.
            guard let namedStyles = namedStyles as? [String: Any], let styles = namedStyles["styles"] as? [[String: Any]],
                  (1...32).contains(styles.count) else { return false }
            let normal = styles.filter { $0["namedStyleType"] as? String == "NORMAL_TEXT" }
            guard normal.count == 1, let parent = normal.first?["textStyle"] as? [String: Any] else { return false }
            return Self.boolean(parent["italic"]) == false && (!hasBold || Self.boolean(parent["bold"]) == false)
        }

        private static func boolean(_ value: Any?) -> Bool? {
            guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return value.boolValue
        }
    }

    struct Edit: Sendable {
        fileprivate let revisionID: String
        let tabID: String
        let index: Int
        let text: String
        let expectedText: String
        let beforeDigest: Data
        let expectedDigest: Data
        var removedLength: Int? = nil
        fileprivate var paragraphIndex: Int? = nil

        var endIndex: Int { index + text.utf16.count }
        var deletesText: Bool { (removedLength ?? 0) > 0 }
        var requestCount: Int { (deletesText ? 1 : 0) + (text.isEmpty ? 0 : 2) }
        var historyVersion: Int {
            if paragraphIndex != nil { return 4 }
            if let removedLength { return removedLength >= 2 && text.utf16.count >= 2 ? 2 : 3 }
            return index == 1 ? 3 : 1
        }
    }

    var digest: Data { digest(for: paragraphTexts.joined(separator: "\n")) }

    static func validInsertionText(_ addition: String) -> Bool {
        let bytes = addition.utf8.prefix(129)
        return (1...128).contains(bytes.count) && bytes.allSatisfy { (32...126).contains($0) }
    }

    static func validReplacementText(_ replacement: String) -> Bool {
        guard replacement.utf16.prefix(129).count <= 128 else { return false }
        return replacement.unicodeScalars.allSatisfy { scalar in
            // Docs strips certain control and private-use scalars. Keep the
            // range on one line, allowing joiners used by natural scripts.
            switch scalar.properties.generalCategory {
            case .format: return scalar.value == 0x200C || scalar.value == 0x200D
            case .control, .privateUse, .lineSeparator, .paragraphSeparator, .unassigned: return false
            default: return true
            }
        }
    }

    func canReplaceParagraph(at index: Int) -> Bool {
        paragraphs.indices.contains(index) && Self.validReplacementText(paragraphs[index].text)
    }

    func canClearParagraph(at index: Int) -> Bool {
        canReplaceParagraph(at: index) && !paragraphs[index].text.isEmpty && paragraphs[index].style == .inherited
    }

    private func digest(for text: String) -> Data {
        var bytes = projection
        bytes.append(0)
        bytes.append(contentsOf: text.utf8)
        return Data(SHA256.hash(data: bytes))
    }

    /// Offset is relative to the native editor's captured UTF-16 buffer. It
    /// must lie inside the paragraph, before its final newline, and on a
    /// complete Character boundary.
    func inserting(_ addition: String, atUTF16 offset: Int) throws -> Edit {
        guard canInsertText, Self.validInsertionText(addition), offset > 0 || text.isEmpty,
              let boundary = Self.boundary(offset, in: text) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let expected = String(text[..<boundary]) + addition + String(text[boundary...])
        guard expected.utf8.count <= Self.maximumTextBytes,
              Self.boundary(offset, in: expected) != nil,
              Self.boundary(offset + addition.utf16.count, in: expected) != nil else { throw GoogleDriveFailure.unsupportedItem }
        return .init(revisionID: revisionID, tabID: tabID, index: paragraphs[0].start + offset, text: addition, expectedText: expected,
                     beforeDigest: digest, expectedDigest: digest(for: expected))
    }

    /// Keep the original paragraph's terminating newline and its style.
    func replacingParagraph(with replacement: String, at index: Int = 0) throws -> Edit {
        guard canReplaceParagraph(at: index), Self.validReplacementText(replacement),
              !replacement.isEmpty || canClearParagraph(at: index) else { throw GoogleDriveFailure.unsupportedItem }
        let current = paragraphs[index]
        guard !replacement.utf8.elementsEqual(current.text.utf8) else { throw GoogleDriveFailure.unsupportedItem }
        var updated = paragraphTexts
        updated[index] = replacement
        let expected = updated.joined(separator: "\n")
        guard expected.utf8.count <= Self.maximumTextBytes else { throw GoogleDriveFailure.unsupportedItem }
        return .init(revisionID: revisionID, tabID: tabID, index: current.start, text: replacement, expectedText: expected,
            beforeDigest: digest, expectedDigest: digest(for: expected), removedLength: current.text.utf16.count,
            paragraphIndex: paragraphs.count > 1 ? index : nil)
    }

    static func observationURL(documentID: String) throws -> URL {
        guard GoogleDriveDesktopPicker.validFileID(documentID) else { throw GoogleDriveFailure.unsupportedItem }
        return documentURL(id: documentID, query: [
            .init(name: "includeTabsContent", value: "true"),
            .init(name: "suggestionsViewMode", value: "SUGGESTIONS_INLINE"),
            .init(name: "commentsViewMode", value: "COMMENTS_VIEW_MODE_INCLUDED"),
            .init(name: "fields", value: "documentId,title,revisionId,suggestionsViewMode,commentsViewMode,comments,suggestions,tabs"),
        ])
    }

    func batchRequest(for edit: Edit) throws -> URLRequest {
        let index = edit.paragraphIndex ?? 0
        guard edit.revisionID == revisionID, edit.tabID == tabID, edit.beforeDigest == digest,
              paragraphs.indices.contains(index) else { throw GoogleDriveFailure.changed }
        let runStyle = paragraphs[index].style
        var updates: [[String: Any]] = []
        if let removed = edit.removedLength, removed > 0 {
            let deletion: [String: Any] = ["tabId": tabID, "startIndex": edit.index, "endIndex": edit.index + removed]
            updates.append(["deleteContentRange": ["range": deletion]])
        }
        if !edit.text.isEmpty {
            let location: [String: Any] = ["tabId": tabID, "index": edit.index]
            let range: [String: Any] = ["tabId": tabID, "startIndex": edit.index, "endIndex": edit.endIndex]
            updates.append(["insertText": ["location": location, "text": edit.text]])
            updates.append(["updateTextStyle": ["range": range, "fields": runStyle.fieldMask, "textStyle": runStyle.insertionStyle]])
        }
        guard !updates.isEmpty else { throw GoogleDriveFailure.unsupportedItem }
        let body: [String: Any] = ["writeControl": ["requiredRevisionId": revisionID, "writeMode": "EDIT"], "requests": updates]
        var request = URLRequest(url: Self.documentURL(id: documentID, batch: true, query: []))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    func acknowledgedRevision(_ data: Data, requestCount: Int = 2) -> String? {
        guard data.count <= Self.maximumMutationResponse,
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["documentId"] as? String == documentID,
              let replies = reply["replies"] as? [[String: Any]], replies.count == requestCount, replies.allSatisfy(\.isEmpty),
              Self.hasNoSuggestionChanges(reply["suggestionResponses"], count: requestCount),
              reply["commentUpdateState"] == nil || reply["commentUpdateState"] as? String == "NO_UPDATES_REQUESTED"
                || reply["commentUpdateState"] as? String == "COMMENT_UPDATE_STATE_UNSPECIFIED",
              let control = reply["writeControl"] as? [String: Any],
              let committed = control["requiredRevisionId"] as? String, committed != revisionID,
              Self.bounded(committed, maximum: 1_024) else { return nil }
        return committed
    }

    private static func hasNoSuggestionChanges(_ value: Any?, count: Int) -> Bool {
        guard let value else { return true }
        guard let replies = value as? [[String: Any]] else { return false }
        return replies.isEmpty || replies.count == count && replies.allSatisfy(\.isEmpty)
    }

    private static func documentURL(id: String, batch: Bool = false, query: [URLQueryItem]) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "docs.googleapis.com"
        parts.path = "/v1/documents/" + id + (batch ? ":batchUpdate" : "")
        parts.queryItems = query.isEmpty ? nil : query
        return parts.url!
    }

    private static func boundary(_ offset: Int, in text: String) -> String.Index? {
        guard offset >= 0, let position = text.utf16.index(text.utf16.startIndex, offsetBy: offset, limitedBy: text.utf16.endIndex),
              let boundary = String.Index(position, within: text), boundary == text.endIndex || text.indices.contains(boundary)
        else { return nil }
        return boundary
    }

    static func decode(_ data: Data, expecting documentID: String) throws -> Self {
        typealias Fields = [String: Any]
        let refusal = GoogleDriveFailure.unsupportedItem
        guard data.count <= maximumResponseBytes else { throw GoogleDriveFailure.responseLimit }
        guard GoogleDriveDesktopPicker.validFileID(documentID),
              var document = try? JSONSerialization.jsonObject(with: data) as? Fields,
              document["documentId"] as? String == documentID,
              let title = document["title"] as? String, bounded(title, maximum: 1_024),
              let revision = document.removeValue(forKey: "revisionId") as? String, bounded(revision, maximum: 1_024),
              document["suggestionsViewMode"] as? String == "SUGGESTIONS_INLINE",
              document["commentsViewMode"] as? String == "COMMENTS_VIEW_MODE_INCLUDED",
              let tabs = document.removeValue(forKey: "tabs") as? [Fields], tabs.count == 1 else { throw refusal }
        var tab = tabs[0]
        guard let properties = tab["tabProperties"] as? Fields,
              let tabID = properties["tabId"] as? String, bounded(tabID, maximum: 128),
              let tabTitle = properties["title"] as? String, bounded(tabTitle, maximum: 1_024),
              properties["parentTabId"] == nil || properties["parentTabId"] as? String == "",
              properties["nestingLevel"] == nil || number(properties["nestingLevel"]) == 0,
              isEmpty(tab["childTabs"]), var native = tab.removeValue(forKey: "documentTab") as? Fields,
              let body = native.removeValue(forKey: "body") as? Fields, Set(body.keys) == ["content"],
              let content = body["content"] as? [Fields], (1...(maximumParagraphs + 1)).contains(content.count),
              Set(document.keys).isSubset(of: ["documentId", "title", "suggestionsViewMode", "commentsViewMode", "comments", "suggestions"]),
              Set(tab.keys).isSubset(of: ["tabProperties", "childTabs", "comments"]) else { throw refusal }
        for key in ["comments", "suggestions", "commentAnchors", "headers", "footers", "footnotes", "lists", "inlineObjects",
                    "positionedObjects", "namedRanges", "dropdownDefinitions"] {
            guard isEmpty(native[key]) && isEmpty(tab[key]) && isEmpty(document[key]) else { throw refusal }
        }
        guard !native.contains(where: { $0.key.hasPrefix("suggested") && !isEmpty($0.value) }) else { throw refusal }
        let leading = content.first.flatMap { $0["sectionBreak"] == nil ? nil : $0 }
        if let leading {
            guard number(leading["endIndex"]) == 1, leading["startIndex"] == nil || number(leading["startIndex"]) == 0,
                  let section = leading["sectionBreak"] as? Fields,
                  Set(leading.keys).isSubset(of: ["startIndex", "endIndex", "sectionBreak"]),
                  Set(section.keys).isSubset(of: ["sectionStyle"]) else { throw refusal }
        }
        let rows = leading == nil ? content[...] : content.dropFirst()
        guard (1...maximumParagraphs).contains(rows.count) else { throw refusal }
        var paragraphs: [Paragraph] = [], shapes: [Fields] = []
        var start = 1
        var bytes = 0
        for row in rows {
            let decoded = try decodeParagraph(row, startingAt: start, namedStyles: native["namedStyles"])
            // A multi-paragraph edit can inherit neighboring text style when
            // inserting at a line boundary. Admit only inherited runs there.
            guard rows.count == 1 || decoded.paragraph.style == .inherited else { throw refusal }
            start = decoded.end
            bytes += decoded.paragraph.text.utf8.count
            paragraphs.append(decoded.paragraph)
            shapes.append(decoded.shape)
        }
        guard bytes + paragraphs.count - 1 <= maximumTextBytes else { throw refusal }

        let section: Any = leading.map { $0 as Any } ?? NSNull()
        if shapes.count == 1 {
            // Keep prior cold-record digests for single-paragraph edits.
            shapes[0]["leadingSection"] = section
            native["body"] = shapes[0]
        } else {
            native["body"] = ["leadingSection": section, "paragraphs": shapes]
        }
        tab["documentTab"] = native
        document["tabs"] = [tab]
        let shape = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        return Self(documentID: documentID, revisionID: revision, title: title, tabID: tabID, tabTitle: tabTitle,
            paragraphs: paragraphs, projection: Data(SHA256.hash(data: shape)))
    }

    private static func decodeParagraph(_ row: [String: Any], startingAt start: Int, namedStyles: Any?)
        throws -> (paragraph: Paragraph, shape: [String: Any], end: Int) {
        typealias Fields = [String: Any]
        let refusal = GoogleDriveFailure.unsupportedItem
        guard Set(row.keys) == ["startIndex", "endIndex", "paragraph"],
              number(row["startIndex"]) == start, let end = number(row["endIndex"]),
              end > start, end <= maximumTextBytes + maximumParagraphs + 1,
              let paragraph = row["paragraph"] as? Fields,
              Set(paragraph.keys) == ["paragraphStyle", "elements"],
              let style = paragraph["paragraphStyle"] as? Fields, style["namedStyleType"] as? String == "NORMAL_TEXT",
              style["headingId"] == nil, style["bullet"] == nil,
              let runs = paragraph["elements"] as? [Fields], (1...64).contains(runs.count) else { throw refusal }
        var complete = ""
        var position = start
        var uniformStyle: RunStyle?
        for element in runs {
            guard Set(element.keys) == ["startIndex", "endIndex", "textRun"],
                  number(element["startIndex"]) == position, let stop = number(element["endIndex"]),
                  let run = element["textRun"] as? Fields, Set(run.keys).isSubset(of: ["content", "textStyle"]),
                  let text = run["content"] as? String, !text.isEmpty, stop == position + text.utf16.count,
                  let runStyle = RunStyle(run["textStyle"]), uniformStyle == nil || uniformStyle == runStyle else { throw refusal }
            uniformStyle = runStyle
            complete += text
            position = stop
        }
        guard let uniformStyle, position == end, complete.last == "\n",
              uniformStyle.canPreserveExplicitFields(over: namedStyles) else { throw refusal }
        let text = String(complete.dropLast())
        guard text.utf8.count <= maximumTextBytes, !text.isEmpty || uniformStyle == .inherited,
              text.unicodeScalars.allSatisfy({ !CharacterSet.newlines.contains($0) && $0.properties.generalCategory != .control })
        else { throw refusal }

        // Equivalent runs and shifted indices share a structural projection.
        // The separate text digest still binds the ordered paragraph contents.
        var shape: Fields = ["paragraphStyle": style, "runBold": uniformStyle.boldProjection]
        if uniformStyle.hasItalic { shape["runItalic"] = true }
        return (.init(text: text, start: start, style: uniformStyle), shape, end)
    }

    static func bounded(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private static func number(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    private static func isEmpty(_ value: Any?) -> Bool {
        value == nil || (value as? [Any])?.isEmpty == true || (value as? [String: Any])?.isEmpty == true
    }
}
