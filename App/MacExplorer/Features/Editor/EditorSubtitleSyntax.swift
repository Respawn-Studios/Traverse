import Foundation

/// Reads only the open UTF-16 draft. Cue payloads and WebVTT settings stay as source text.
enum EditorSubtitleSyntax {
    enum Format: Equatable, Sendable {
        case subRip, webVTT

        init?(_ language: TextSyntaxLanguage?) {
            switch language {
            case .subRip: self = .subRip
            case .webVTT: self = .webVTT
            default: return nil
            }
        }

        var counterpart: Self { self == .subRip ? .webVTT : .subRip }
        var title: String { self == .subRip ? "SubRip" : "WebVTT" }
    }

    enum ShiftFailure: Error, Equatable, Sendable {
        case noCues, invalidCue, limit, inlineCueTimes, outsideTimeline

        var message: String {
            switch self {
            case .noCues: "This draft has no complete subtitle cues."
            case .invalidCue: "Check the cue timing marked in the draft before shifting times."
            case .limit: "This draft is too large to shift all cue times in one edit."
            case .inlineCueTimes: "This WebVTT draft has inline timestamps. Shift those cues by hand."
            case .outsideTimeline: "The shift would put a cue outside the supported time range."
            }
        }
    }

    enum CueLookup: Equatable, Sendable {
        case active(offset: Int, matching: Int)
        case outsideCues, invalidDraft, limited
    }

    enum ConversionFailure: Error, Equatable, Sendable {
        case noCues, invalidDraft, limit, formatSpecificContent, unsortedTimes, outsideTimeline

        var message: String {
            switch self {
            case .noCues: "This draft has no complete subtitle cues."
            case .invalidDraft: "Check the cue timing marked in the draft before converting."
            case .limit: "This draft is too large to convert in one copy."
            case .formatSpecificContent: "Copy as another format requires plain cues without markup, custom identifiers, settings, or metadata."
            case .unsortedTimes: "Put the cues in order by start time before converting."
            case .outsideTimeline: "Some cue times exceed SubRip’s 99-hour range."
            }
        }
    }

    private static let maximumUnits = 512 << 10
    private static let maximumCues = 8_192
    private static let maximumMetadataBlocks = TextSyntax.maximumTokens - 5 * maximumCues
    private static let maximumShift = 86_400_000
    private static let inlineTimestamp = try? NSRegularExpression(pattern: #"<[0-9]{2,}:"#)

    private struct Cue {
        let start: Timestamp
        let end: Timestamp
        let line: Int
        let arrow: NSRange
        let settings: NSRange?
        let identifier: NSRange?
        let payload: NSRange?
    }

    private struct Timestamp {
        let range: NSRange
        let value: Int
        let hourDigits: Int?
        let format: Format

        init?(_ token: NSRange, in source: NSString, format: Format) {
            guard (9...14).contains(token.length) else { return nil }
            let text = source.substring(with: token)
            let fractions = text.split(separator: format == .subRip ? "," : ".", omittingEmptySubsequences: false)
            guard fractions.count == 2, fractions[1].utf8.count == 3,
                  let milliseconds = Self.decimal(fractions[1]) else { return nil }
            let clock = fractions[0].split(separator: ":", omittingEmptySubsequences: false)
            guard (format == .subRip ? clock.count == 3 : (2...3).contains(clock.count)),
                  clock[clock.count - 2].utf8.count == 2, clock[clock.count - 1].utf8.count == 2,
                  let minutes = Self.decimal(clock[clock.count - 2]), minutes < 60,
                  let seconds = Self.decimal(clock[clock.count - 1]), seconds < 60 else { return nil }
            let hours: Int
            if clock.count == 3 {
                let width = clock[0].utf8.count
                guard (format == .subRip ? width == 2 : (2...4).contains(width)),
                      let parsed = Self.decimal(clock[0]) else { return nil }
                hourDigits = width
                hours = parsed
            } else {
                hourDigits = nil
                hours = 0
            }
            range = token
            value = (hours * 3_600 + minutes * 60 + seconds) * 1_000 + milliseconds
            self.format = format
        }

        func shifting(by amount: Int) throws -> String {
            let shifted = value + amount
            guard shifted >= 0, shifted / 3_600_000 <= (format == .subRip ? 99 : 9_999)
            else { throw ShiftFailure.outsideTimeline }
            return Self.formatted(shifted, as: format, hourDigits: hourDigits)
        }

        func converting(to target: Format) throws -> String {
            guard target != .subRip || value / 3_600_000 <= 99 else { throw ConversionFailure.outsideTimeline }
            return Self.formatted(value, as: target, hourDigits: 2)
        }

        private static func formatted(_ time: Int, as format: Format, hourDigits: Int?) -> String {
            func padded(_ number: Int, width: Int) -> String {
                let text = String(number)
                return String(repeating: "0", count: max(0, width - text.count)) + text
            }
            let hours = time / 3_600_000
            let minutes = padded(time / 60_000 % 60, width: 2)
            let seconds = padded(time / 1_000 % 60, width: 2)
            let milliseconds = padded(time % 1_000, width: 3)
            let beginning = hourDigits != nil || hours > 0 ? padded(hours, width: hourDigits ?? 2) + ":" : ""
            return beginning + minutes + ":" + seconds + (format == .subRip ? "," : ".") + milliseconds
        }

        private static func decimal(_ digits: Substring) -> Int? {
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(digits)
        }
    }

    private struct Read {
        var cues: [Cue] = []
        var blockTokens: [TextSyntaxToken] = []
        var diagnostic: EditorDiagnostic?
        var limited = false
        var hasHeaderMetadata = false
    }

    static func prepare(_ text: String, format: Format, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        let source = text as NSString
        guard let result = read(source, format: format, lines: lines, cancelled: cancelled) else {
            return (.plain(.cancelled), .init(availability: .limited, entries: []))
        }
        var tokens = result.blockTokens
        for cue in result.cues {
            if let identifier = cue.identifier { tokens.append(.init(range: identifier, kind: .property)) }
            tokens.append(.init(range: cue.start.range, kind: .number))
            tokens.append(.init(range: cue.arrow, kind: .punctuation))
            tokens.append(.init(range: cue.end.range, kind: .number))
            if let settings = cue.settings { tokens.append(.init(range: settings, kind: .property)) }
        }
        tokens.sort { $0.range.location < $1.range.location }
        let entries = result.cues.prefix(EditorDocumentOutline.maximumEntries).map { cue in
            let time = source.substring(with: cue.start.range)
            let summary = cue.payload.map { payload in
                let text = source.substring(with: .init(location: payload.location,
                    length: min(payload.length, EditorDocumentOutline.maximumTitleUnits)))
                return String(text.prefix(72).prefix(while: { !$0.isNewline })).trimmingCharacters(in: .whitespaces)
            } ?? ""
            return EditorDocumentOutline.Entry(title: summary.isEmpty ? time : time + " · " + summary,
                line: cue.line, offset: cue.start.range.location, depth: 0, kind: .subtitleCue)
        }
        return (.tokens(tokens), .init(availability: result.limited || result.cues.count > entries.count ? .limited : .ready,
                                     entries: entries, diagnostic: result.diagnostic))
    }

    static func parseShift(_ text: String) -> Int? {
        let value = text.trimmingCharacters(in: .whitespaces)
        let hasSign = value.first == "+" || value.first == "-"
        let digits = hasSign ? value.dropFirst() : value[...]
        guard (1...8).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let amount = Int(value), amount != 0, (-maximumShift...maximumShift).contains(amount) else { return nil }
        return amount
    }

    static func navigationTime(_ input: String, format: Format) -> Int? {
        guard input.utf8.count <= 24 else { return nil }
        var clock = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        if !clock.contains(".") { clock += ".000" }
        let source = clock as NSString
        guard let time = Timestamp(.init(location: 0, length: source.length), in: source, format: .webVTT),
              format == .webVTT || time.value < 100 * 3_600_000 else { return nil }
        return time.value
    }

    static func locateCue(in text: String, format: Format, at milliseconds: Int) throws -> CueLookup {
        guard text.utf16.count <= maximumUnits else { return .limited }
        guard let parsed = read(text as NSString, format: format, lines: .init(text), cancelled: { Task.isCancelled }) else {
            throw CancellationError()
        }
        if parsed.limited { return .limited }
        if parsed.diagnostic != nil { return .invalidDraft }
        var offset: Int?, count = 0
        for cue in parsed.cues where cue.start.value <= milliseconds && milliseconds < cue.end.value {
            if offset == nil { offset = cue.start.range.location }
            count += 1
        }
        return offset.map { .active(offset: $0, matching: count) } ?? .outsideCues
    }

    static func convert(_ text: String, from format: Format) throws -> String {
        try Task.checkCancellation()
        guard text.utf16.count <= maximumUnits else { throw ConversionFailure.limit }
        let source = text as NSString
        guard let parsed = read(source, format: format, lines: .init(text), cancelled: { Task.isCancelled }) else {
            throw CancellationError()
        }
        guard !parsed.limited else { throw ConversionFailure.limit }
        guard parsed.diagnostic == nil else { throw ConversionFailure.invalidDraft }
        guard !parsed.cues.isEmpty else { throw ConversionFailure.noCues }
        guard !parsed.hasHeaderMetadata, parsed.blockTokens.count == (format == .webVTT ? 1 : 0) else {
            throw ConversionFailure.formatSpecificContent
        }

        let target = format.counterpart
        var output = target == .webVTT ? "WEBVTT\n\n" : ""
        var outputBytes = output.utf8.count, previousStart = -1
        for (index, cue) in parsed.cues.enumerated() {
            try Task.checkCancellation()
            guard cue.start.value >= previousStart else { throw ConversionFailure.unsortedTimes }
            previousStart = cue.start.value
            let sequence = String(index + 1)
            let identifier = cue.identifier.map { source.substring(with: $0).trimmingCharacters(in: .whitespaces) }
            guard cue.settings == nil, let payload = cue.payload,
                  target != .subRip || identifier == nil || identifier == sequence else { throw ConversionFailure.formatSpecificContent }
            let contents = source.substring(with: payload).replacingOccurrences(of: "\r\n", with: "\n")
            guard !contents.unicodeScalars.contains(where: {
                $0 == "<" || $0 == ">" || $0 == "&" || $0.value < 32 && $0 != "\n" && $0 != "\t"
            }) else { throw ConversionFailure.formatSpecificContent }
            let start = try cue.start.converting(to: target), end = try cue.end.converting(to: target)
            let block = "\(identifier ?? sequence)\n\(start) --> \(end)\n\(contents)\n\n"
            outputBytes += block.utf8.count
            guard outputBytes <= maximumUnits else { throw ConversionFailure.limit }
            output.append(block)
        }
        return output
    }

    static func shift(_ text: String, format: Format, by amount: Int, selecting selection: NSRange) throws
        -> EditorIndentationReplacement {
        guard text.utf16.count <= maximumUnits else { throw ShiftFailure.limit }
        guard amount != 0, (-maximumShift...maximumShift).contains(amount) else { throw ShiftFailure.outsideTimeline }
        let original = text as NSString
        guard selection.location >= 0, selection.location <= original.length, selection.length >= 0,
              selection.length <= original.length - selection.location else { throw ShiftFailure.invalidCue }
        guard let read = read(original, format: format, lines: .init(text), cancelled: { Task.isCancelled }) else {
            throw CancellationError()
        }
        guard read.diagnostic == nil else { throw ShiftFailure.invalidCue }
        guard !read.limited else { throw ShiftFailure.limit }
        guard let first = read.cues.first, let last = read.cues.last else { throw ShiftFailure.noCues }
        let affected = NSRange(location: first.start.range.location, length: NSMaxRange(last.end.range) - first.start.range.location)
        var updates: [(range: NSRange, text: String)] = []
        for cue in read.cues {
            try Task.checkCancellation()
            if format == .webVTT, let payload = cue.payload {
                guard let inlineTimestamp, inlineTimestamp.firstMatch(in: text, range: payload) == nil else {
                    throw ShiftFailure.inlineCueTimes
                }
            }
            updates.append((cue.start.range, try cue.start.shifting(by: amount)))
            updates.append((cue.end.range, try cue.end.shifting(by: amount)))
        }
        var replacement = ""
        replacement.reserveCapacity(affected.length)
        var position = affected.location
        for update in updates {
            try Task.checkCancellation()
            replacement.append(original.substring(with: .init(location: position, length: update.range.location - position)))
            replacement.append(update.text)
            position = NSMaxRange(update.range)
        }
        func adjusted(_ offset: Int) -> Int {
            var delta = 0
            for update in updates where update.range.location < offset {
                let width = update.text.utf16.count
                if offset < NSMaxRange(update.range) {
                    return delta + update.range.location + min(offset - update.range.location, width)
                }
                delta += width - update.range.length
            }
            return offset + delta
        }
        let start = adjusted(selection.location), end = adjusted(NSMaxRange(selection))
        return .init(range: affected, text: replacement, selection: .init(location: start, length: end - start))
    }

    private static func read(_ source: NSString, format: Format, lines: EditorLineIndex, cancelled: @Sendable () -> Bool) -> Read? {
        guard source.length <= maximumUnits else { return .init(limited: true) }
        var result = Read()
        let count = lines.contentLineCount
        guard count > 0 else { return result }
        func content(_ row: Int) -> NSRange {
            guard let range = lines.contentRange(at: row) else { return .init(location: source.length, length: 0) }
            let carriage = range.length > 0 && source.character(at: NSMaxRange(range) - 1) == 13
            return .init(location: range.location, length: range.length - (carriage ? 1 : 0))
        }
        func issue(_ row: Int, _ message: String) -> EditorDiagnostic {
            .init(offset: content(row).location, line: row + 1, column: 1, message: message)
        }
        var row = 0
        if format == .webVTT {
            let header = content(0)
            let value = source.substring(with: header)
            let name = value.first == "\u{FEFF}" ? value.dropFirst() : value[...]
            guard (name == "WEBVTT" || name.hasPrefix("WEBVTT ") || name.hasPrefix("WEBVTT\t")),
                  !name.contains("-->") else {
                result.diagnostic = issue(0, "A WebVTT file starts with WEBVTT.")
                return result
            }
            result.blockTokens.append(.init(range: header, kind: .keyword))
            result.hasHeaderMetadata = name != "WEBVTT"
            row += 1
            while row < count, content(row).length > 0 {
                if cancelled() { return nil }
                result.hasHeaderMetadata = true
                if source.range(of: "-->", options: .literal, range: content(row)).location != NSNotFound {
                    result.diagnostic = issue(row, "Separate the WebVTT header from the first cue with a blank line.")
                    return result
                }
                row += 1
            }
        }
        while row < count {
            if cancelled() { return nil }
            let first = content(row)
            if first.length == 0 { row += 1; continue }
            let top = row
            row += 1
            while row < count, content(row).length > 0 {
                if cancelled() { return nil }
                row += 1
            }
            let blockEnd = NSMaxRange(content(row - 1))
            if format == .webVTT, first.length >= 4 {
                let line = source.substring(with: first)
                let block = NSRange(location: first.location, length: blockEnd - first.location)
                let note = line == "NOTE" || line.hasPrefix("NOTE ") || line.hasPrefix("NOTE\t")
                let metadata = (line == "STYLE" || line == "REGION")
                    && source.range(of: "-->", options: .literal, range: block).location == NSNotFound
                if note || metadata {
                    guard result.blockTokens.count < maximumMetadataBlocks else { result.limited = true; return result }
                    result.blockTokens.append(.init(range: block, kind: .comment))
                    continue
                }
            }
            let hasArrow = source.range(of: "-->", options: .literal, range: first).location != NSNotFound
            let timingRow = format == .webVTT && hasArrow ? top : top + 1
            let identifier = timingRow == top ? nil : first
            if format == .subRip {
                let trimmed = source.substring(with: first).trimmingCharacters(in: .whitespaces)
                guard (1...9).contains(trimmed.utf8.count), trimmed.utf8.allSatisfy({ (48...57).contains($0) }) else {
                    result.diagnostic = issue(top, "A SubRip cue starts with its number.")
                    return result
                }
            }
            guard timingRow < row,
                  let parsed = readTiming(content(timingRow), in: source, format: format) else {
                result.diagnostic = issue(min(timingRow, row - 1), "A cue needs two valid timestamps with its end after its start.")
                return result
            }
            guard result.cues.count < maximumCues else { result.limited = true; return result }
            let payloadStart = timingRow + 1 < row ? content(timingRow + 1).location : blockEnd
            let payload = payloadStart < blockEnd ? NSRange(location: payloadStart, length: blockEnd - payloadStart) : nil
            if let payload, source.range(of: "-->", options: .literal, range: payload).location != NSNotFound {
                result.diagnostic = issue(timingRow + 1, "Separate each cue with a blank line.")
                return result
            }
            result.cues.append(.init(start: parsed.start, end: parsed.end, line: timingRow + 1,
                                     arrow: parsed.arrow, settings: parsed.settings, identifier: identifier, payload: payload))
        }
        return result
    }

    private static func readTiming(_ range: NSRange, in source: NSString, format: Format)
        -> (start: Timestamp, end: Timestamp, arrow: NSRange, settings: NSRange?)? {
        let arrow = source.range(of: "-->", options: .literal, range: range)
        let end = NSMaxRange(range)
        func space(_ offset: Int) -> Bool { source.character(at: offset) == 32 || source.character(at: offset) == 9 }
        guard arrow.location != NSNotFound, range.location < arrow.location, NSMaxRange(arrow) < end,
              space(arrow.location - 1), space(NSMaxRange(arrow)) else { return nil }
        var leftEnd = arrow.location
        while leftEnd > range.location, space(leftEnd - 1) { leftEnd -= 1 }
        var leftStart = range.location
        while leftStart < leftEnd, space(leftStart) { leftStart += 1 }
        var rightStart = NSMaxRange(arrow)
        while rightStart < end, space(rightStart) { rightStart += 1 }
        var rightEnd = rightStart
        while rightEnd < end, !space(rightEnd) { rightEnd += 1 }
        var settingsStart = rightEnd
        while settingsStart < end, space(settingsStart) { settingsStart += 1 }
        let settings = settingsStart == end ? nil : NSRange(location: settingsStart, length: end - settingsStart)
        if let settings, source.range(of: "-->", options: .literal, range: settings).location != NSNotFound { return nil }
        guard let from = Timestamp(.init(location: leftStart, length: leftEnd - leftStart), in: source, format: format),
              let until = Timestamp(.init(location: rightStart, length: rightEnd - rightStart), in: source, format: format),
              until.value > from.value else { return nil }
        return (from, until, arrow, settings)
    }
}
