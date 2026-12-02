import Foundation

enum EditorDraftReferenceDirection: Equatable, Sendable { case target, references }

enum EditorDraftReferenceResult: Equatable, Sendable {
    struct Match: Equatable, Sendable {
        let offset: Int
        let line: Int
        let excerpt: String
    }

    case unavailable(String)
    case matches(identifier: String, rows: [Match], hasMore: Bool)

    static let maximumMatches = 128

    static func locations(_ ranges: [NSRange], named identifier: String, in draft: String) -> Self {
        let source = draft as NSString, lines = EditorLineIndex(draft)
        let rows = ranges.prefix(maximumMatches).compactMap { range -> Match? in
            guard let excerpt = EditorFindPlan.excerpt(for: range, in: source, lines: lines) else { return nil }
            return .init(offset: range.location, line: excerpt.line, excerpt: excerpt.text)
        }
        return .matches(identifier: identifier, rows: rows, hasMore: ranges.count > maximumMatches)
    }
}

/// Source navigation for literal anchors in the open draft. The syntax pass
/// keeps comments, raw text and quoted attributes out of the tag walk.
enum EditorHTMLFragments {
    private struct Tag {
        let name: String
        let nameEnd: Int
        let isClosing: Bool
    }

    private struct AnchorKey: Hashable {
        enum Kind: String { case id, name }
        let kind: Kind
        let value: Data
    }

    private struct Link {
        let raw: Data
        let decoded: Data?
        let range: NSRange
    }

    private static let fragmentCharacters = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%'()*+,-./:;=?@[\\]^_{|}~")

    static func find(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                     cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes,
              case .tokens(let tokens) = TextSyntax.color(draft, language: .html, cancelled: cancelled) else {
            return .unavailable("Traverse couldn’t check the complete HTML draft for this fragment.")
        }
        let source = draft as NSString
        var anchors: [AnchorKey: [NSRange]] = [:]
        var links: [Link] = []
        var selectedAnchor: AnchorKey?
        var selectedLink: Link?
        var pending: Tag?
        var templateDepth = 0
        var inNoScript = false

        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .unavailable("") }
            guard token.kind == .punctuation else { continue }
            let start = token.range.location
            let mark = source.character(at: start)
            if mark == 60 {
                pending = nil
                let closing = token.range.length == 2 && source.character(at: start + 1) == 47
                guard (token.range.length == 1 || closing), index + 1 < tokens.count else { continue }
                let name = tokens[index + 1]
                guard name.kind == .keyword, name.range.location == NSMaxRange(token.range),
                      name.range.length <= 180 else { continue }
                pending = Tag(name: source.substring(with: name.range).lowercased(),
                              nameEnd: NSMaxRange(name.range), isClosing: closing)
                continue
            }
            let closingMark = mark == 62 && token.range.length == 1 || mark == 47 && token.range.length == 2
            guard closingMark, let tag = pending else { continue }
            pending = nil
            if inNoScript {
                if tag.isClosing, tag.name == "noscript" { inNoScript = false }
                continue
            }
            if tag.isClosing {
                if tag.name == "template", templateDepth > 0 { templateDepth -= 1 }
                continue
            }
            if tag.name == "noscript" { inNoScript = true }
            let isOuter = templateDepth == 0
            if tag.name == "template" { templateDepth += 1 }
            guard isOuter else { continue }
            let attributes = attributes(in: source, from: tag.nameEnd, to: NSMaxRange(token.range) - 1)
            if tag.name == "base", attributes == nil || attributes?["href"] != nil {
                return .unavailable("This draft has a base URL element. Its fragment links may point to another document.")
            }
            guard let attributes else { continue }
            for kind in [AnchorKey.Kind.id, .name] {
                guard kind == .id || tag.name == "a", let range = attributes[kind.rawValue],
                      let value = literal(in: range, source: source) else { continue }
                let key = AnchorKey(kind: kind, value: Data(value.utf8))
                anchors[key, default: []].append(range)
                if contains(caret, in: range) { selectedAnchor = key }
            }
            if (tag.name == "a" || tag.name == "area"), let range = attributes["href"],
               let link = link(in: range, source: source) {
                links.append(link)
                if contains(caret, in: range) { selectedLink = link }
            }
        }
        guard !cancelled() else { return .unavailable("") }

        func target(of link: Link) -> AnchorKey? {
            for value in [link.raw, link.decoded].compactMap({ $0 }) {
                for kind in [AnchorKey.Kind.id, .name] {
                    let key = AnchorKey(kind: kind, value: value)
                    if anchors[key] != nil { return key }
                }
            }
            return nil
        }
        let key: AnchorKey
        let ranges: [NSRange]
        switch direction {
        case .target:
            guard let selectedLink else {
                return .unavailable("Place the caret in an HTML link with a fragment such as #details.")
            }
            guard let found = target(of: selectedLink), let destinations = anchors[found] else {
                return .unavailable("No matching anchor was found in this HTML draft.")
            }
            key = found
            ranges = destinations
        case .references:
            guard let selectedAnchor else {
                return .unavailable("Place the caret in an id or named anchor in this HTML draft.")
            }
            key = selectedAnchor
            ranges = links.lazy.filter { target(of: $0) == selectedAnchor }
                .prefix(EditorDraftReferenceResult.maximumMatches + 1).map(\.range)
            guard !ranges.isEmpty else { return .unavailable("No fragment links point to this anchor in the draft.") }
        }
        return .locations(ranges, named: String(decoding: key.value, as: UTF8.self), in: draft)
    }

    private static func contains(_ caret: Int, in range: NSRange) -> Bool {
        range.location <= caret && caret <= NSMaxRange(range)
    }

    private static func literal(in range: NSRange, source: NSString) -> String? {
        guard (1...256).contains(range.length) else { return nil }
        let value = source.substring(with: range)
        guard value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && !(0x7F...0x9F).contains($0.value) }),
              !value.contains("&") else { return nil }
        return value
    }

    private static func link(in range: NSRange, source: NSString) -> Link? {
        guard let value = literal(in: range, source: source), value.hasPrefix("#"),
              !value.contains(":~:") else { return nil }
        let fragment = String(value.dropFirst())
        guard !fragment.isEmpty, let raw = fragment.addingPercentEncoding(withAllowedCharacters: fragmentCharacters),
              let decoded = raw.removingPercentEncoding else { return nil }
        return Link(raw: Data(raw.utf8), decoded: raw == decoded ? nil : Data(decoded.utf8), range: range)
    }

    /// Read the complete start tag. Token colors alone cannot distinguish an
    /// unquoted attribute value from the next attribute name.
    private static func attributes(in source: NSString, from start: Int, to end: Int) -> [String: NSRange]? {
        var offset = start
        var attributes: [String: NSRange] = [:]
        func isSpace(_ unit: UInt16) -> Bool { EditorLexicalCursor.white(unit) || unit == 12 }
        func skipSpace() {
            while offset < end, isSpace(source.character(at: offset)) { offset += 1 }
        }
        while offset < end {
            if offset == end - 1, source.character(at: offset) == 47 { break }
            guard isSpace(source.character(at: offset)) else { return nil }
            skipSpace()
            if offset == end || offset == end - 1 && source.character(at: offset) == 47 { break }
            let nameStart = offset
            while offset < end {
                let unit = source.character(at: offset)
                if isSpace(unit) || unit == 61 { break }
                guard ![0, 34, 39, 47, 60].contains(unit) else { return nil }
                offset += 1
            }
            let nameEnd = offset
            guard nameEnd > nameStart else { return nil }
            let name = source.substring(with: .init(location: nameStart, length: nameEnd - nameStart)).lowercased()
            skipSpace()
            var value = NSRange(location: nameEnd, length: 0)
            if offset < end, source.character(at: offset) == 61 {
                offset += 1
                skipSpace()
                guard offset < end else { return nil }
                let quote = source.character(at: offset)
                if quote == 34 || quote == 39 {
                    offset += 1
                    let valueStart = offset
                    while offset < end, source.character(at: offset) != quote { offset += 1 }
                    guard offset < end else { return nil }
                    value = .init(location: valueStart, length: offset - valueStart)
                    offset += 1
                } else {
                    let valueStart = offset
                    while offset < end, !isSpace(source.character(at: offset)) {
                        guard ![0, 34, 39, 60, 61, 96].contains(source.character(at: offset)) else { return nil }
                        offset += 1
                    }
                    value = .init(location: valueStart, length: offset - valueStart)
                }
            } else {
                offset = nameEnd
            }
            if ["href", "id", "name"].contains(name), attributes[name] == nil { attributes[name] = value }
        }
        return attributes
    }
}
