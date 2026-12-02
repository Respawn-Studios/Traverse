import Foundation

/// Source navigation for the folded content lines in iCalendar and vCard.
/// Values remain in the editor buffer, including URLs and attachment text.
enum EditorContentLineSyntax {
    enum Format: Equatable, Sendable {
        case iCalendar, vCard

        init?(_ language: TextSyntaxLanguage) {
            switch language {
            case .iCalendar: self = .iCalendar
            case .vCard: self = .vCard
            default: return nil
            }
        }

        var root: String { self == .iCalendar ? "VCALENDAR" : "VCARD" }
        var title: String { self == .iCalendar ? "iCalendar" : "vCard" }
        var kind: EditorDocumentOutline.Entry.Kind { self == .iCalendar ? .calendarComponent : .contactCard }
    }

    private static let maximumUnits = 512 << 10
    private static let maximumDepth = 32
    private static let maximumPieces = 128
    private static let times: Set<String> = ["DTSTART", "DTEND", "DTSTAMP", "DUE", "CREATED",
        "COMPLETED", "LAST-MODIFIED", "RECURRENCE-ID", "EXDATE", "RDATE"]

    private struct LogicalLine {
        private struct Piece {
            let source: Range<Int>
            let start: Int
        }

        private var pieces: [Piece] = []
        var units: [UInt16] = []
        let firstLine: Int
        var lineAfterHeader: Int
        let offset: Int

        init(firstLine: Int, lineAfterHeader: Int, offset: Int) {
            self.firstLine = firstLine
            self.lineAfterHeader = lineAfterHeader
            self.offset = offset
        }

        mutating func append(_ range: Range<Int>, in source: [UInt16]) -> Bool {
            guard pieces.count < EditorContentLineSyntax.maximumPieces else { return false }
            pieces.append(.init(source: range, start: units.count))
            units.append(contentsOf: source[range])
            return true
        }

        func emit(_ range: Range<Int>, as kind: TextSyntaxToken.Kind, to tokens: inout [TextSyntaxToken]) {
            for piece in pieces {
                let start = max(piece.start, range.lowerBound)
                let end = min(piece.start + piece.source.count, range.upperBound)
                if start < end {
                    tokens.append(.init(range: .init(location: piece.source.lowerBound + start - piece.start, length: end - start), kind: kind))
                }
            }
        }

        func header(_ format: Format) -> (key: String, nameStart: Int, nameEnd: Int, valueStart: Int)? {
            let firstEnd = units.prefix(while: EditorContentLineSyntax.nameCharacter).count
            guard (1...128).contains(firstEnd), firstEnd < units.count else { return nil }
            let nameStart = format == .vCard && units[firstEnd] == 46 ? firstEnd + 1 : 0
            let nameEnd = nameStart == 0 ? firstEnd
                : nameStart + units[nameStart...].prefix(while: EditorContentLineSyntax.nameCharacter).count
            guard (1...128).contains(nameEnd - nameStart), nameEnd < units.count,
                  units[nameEnd] == 58 || units[nameEnd] == 59 else { return nil }
            var quoted = false
            for index in nameEnd..<units.count {
                switch units[index] {
                case 34: quoted.toggle()
                case 58 where !quoted:
                    return (String(decoding: units[nameStart..<nameEnd], as: UTF16.self).uppercased(), nameStart, nameEnd, index + 1)
                default: break
                }
            }
            return nil
        }
    }

    private struct Component {
        let name: String
        let line: Int
        let header: Int
        let offset: Int
        let depth: Int
        let visible: Bool
        var summary: String?

        func entry(for format: Format) -> EditorDocumentOutline.Entry {
            let title = if format == .vCard { summary ?? name } else { summary.map { name + " · " + $0 } ?? name }
            return .init(title: title, line: line, offset: offset, depth: depth, kind: format.kind)
        }
    }

    static func prepare(_ text: String, format: Format, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), .init(availability: .limited, entries: [])) }
        guard lines.length <= maximumUnits else { return (.plain(.tokenBudget), .init(availability: .limited, entries: [])) }
        let source = Array(text.utf16)
        var tokens: [TextSyntaxToken] = [], stack: [Component] = []
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var row = 0, count = 0
        var diagnostic: EditorDiagnostic?

        func range(for line: Int) -> Range<Int>? {
            guard let content = lines.contentRange(at: line) else { return nil }
            let end = NSMaxRange(content)
            let start = line == 0 && content.length > 0 && source[0] == 0xfeff ? 1 : content.location
            let last = end > start && source[end - 1] == 13 ? end - 1 : end
            return start..<last
        }
        func issue(_ line: LogicalLine, _ message: String) -> EditorDiagnostic {
            .init(offset: line.offset, line: line.firstLine, column: 1, message: message)
        }

        while let first = range(for: row) {
            if cancelled() { return (.plain(.cancelled), .init(availability: .limited, entries: [])) }
            row += 1
            if first.isEmpty { continue }
            var content = LogicalLine(firstLine: row, lineAfterHeader: row, offset: first.lowerBound)
            if source[first.lowerBound] == 32 || source[first.lowerBound] == 9 {
                diagnostic = issue(content, "A continued line needs a property on the preceding line.")
                break
            }
            _ = content.append(first, in: source)
            while let continuation = range(for: row), !continuation.isEmpty,
                  source[continuation.lowerBound] == 32 || source[continuation.lowerBound] == 9 {
                if cancelled() { return (.plain(.cancelled), .init(availability: .limited, entries: [])) }
                let fragment = (continuation.lowerBound + 1)..<continuation.upperBound
                guard content.append(fragment, in: source) else {
                    return (.plain(.tokenBudget), .init(availability: .limited, entries: []))
                }
                row += 1
                content.lineAfterHeader = row
            }
            guard let property = content.header(format) else {
                diagnostic = issue(content, "This \(format.title) property needs a name and a colon before its value.")
                break
            }
            let marker = property.key == "BEGIN" || property.key == "END"
            content.emit(0..<property.nameStart, as: .type, to: &tokens)
            content.emit(property.nameStart..<property.nameEnd, as: marker ? .keyword : .property, to: &tokens)
            content.emit(property.nameEnd..<(property.valueStart - 1), as: .type, to: &tokens)
            content.emit((property.valueStart - 1)..<property.valueStart, as: .punctuation, to: &tokens)
            let value = property.valueStart..<content.units.count
            let dated = format == .iCalendar && times.contains(property.key)
            content.emit(value, as: marker ? .keyword : (dated ? .number : .string), to: &tokens)
            guard tokens.count <= TextSyntax.maximumTokens else {
                return (.plain(.tokenBudget), .init(availability: .limited, entries: []))
            }

            if marker {
                guard property.nameStart == 0, property.valueStart == property.nameEnd + 1, (1...128).contains(value.count),
                      content.units[value].allSatisfy(nameCharacter) else {
                    diagnostic = issue(content, "A \(format.title) delimiter needs a single component name.")
                    break
                }
                let name = String(decoding: content.units[value], as: UTF16.self).uppercased()
                if property.key == "BEGIN" {
                    guard stack.isEmpty ? name == format.root : format == .iCalendar && name != format.root else {
                        diagnostic = issue(content, format == .vCard
                            ? "Start each contact with BEGIN:VCARD and close it with END:VCARD."
                            : "Start each calendar with BEGIN:VCALENDAR.")
                        break
                    }
                    guard stack.count < maximumDepth else {
                        return (.plain(.tokenBudget), .init(availability: .limited, entries: []))
                    }
                    stack.append(.init(name: name, line: content.firstLine, header: content.lineAfterHeader,
                        offset: content.offset, depth: stack.count, visible: count < EditorDocumentOutline.maximumEntries, summary: nil))
                    count += 1
                } else {
                    guard let component = stack.last, component.name == name else {
                        diagnostic = issue(content, "This END line closes a different component.")
                        break
                    }
                    stack.removeLast()
                    if component.visible {
                        let entry = component.entry(for: format)
                        entries.append(entry)
                        scopes.append(.init(entry: entry, end: content.offset, contentStartsAfterLine: component.header))
                    }
                }
                continue
            }
            guard let index = stack.indices.last else {
                diagnostic = issue(content, format == .vCard ? "Place this property inside a contact." : "Place this property inside a calendar component.")
                break
            }
            let namesComponent = switch format {
            case .iCalendar: property.key == "SUMMARY" || property.key == "TZID" && stack[index].name == "VTIMEZONE"
            case .vCard: property.key == "FN"
            }
            if stack[index].summary == nil && namesComponent {
                stack[index].summary = summary(content.units[value])
            }
        }
        if diagnostic == nil, let remaining = stack.last {
            diagnostic = .init(offset: remaining.offset, line: remaining.line, column: 1, message: "This component needs a matching END line.")
        }
        entries.append(contentsOf: stack.filter(\.visible).map { $0.entry(for: format) })
        return (.tokens(tokens), .init(availability: count > EditorDocumentOutline.maximumEntries ? .limited : .ready,
            entries: entries.sorted { $0.offset < $1.offset }, scopes: scopes.sorted { $0.entry.offset < $1.entry.offset },
            diagnostic: diagnostic))
    }

    private static func nameCharacter(_ unit: UInt16) -> Bool {
        (65...90).contains(unit) || (97...122).contains(unit) || (48...57).contains(unit) || unit == 45
    }

    private static func summary(_ units: ArraySlice<UInt16>) -> String? {
        var title = "", escaping = false
        for scalar in String(decoding: units.prefix(512), as: UTF16.self).unicodeScalars {
            if escaping {
                escaping = false
                if scalar == "n" || scalar == "N" { title.append(" "); continue }
                if scalar != "\\" && scalar != "," && scalar != ";" { title.append("\\") }
            } else if scalar == "\\" {
                escaping = true
                continue
            }
            if CharacterSet.controlCharacters.contains(scalar) || (0x202a...0x202e).contains(scalar.value)
                || (0x2066...0x2069).contains(scalar.value) { title.append(" ") }
            else { title.unicodeScalars.append(scalar) }
        }
        let displayed = String(title.prefix(72)).trimmingCharacters(in: .whitespaces)
        return displayed.isEmpty ? nil : displayed
    }
}
