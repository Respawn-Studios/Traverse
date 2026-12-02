import FileOperations
import Foundation

/// Explains which side of a comparison changed since the remote draft opened.
/// The ranges are presentation data and carry no edit or remote write authority.
enum EditorDraftChanges: Equatable, Sendable {
    private static let maximumBytes = 128 * 1_024
    private static let maximumLines = 4_096
    private static let maximumRegions = 128

    enum Origin: Hashable, Sendable {
        case draftOnly, originalOnly, sameChange, bothChanged

        var caption: String {
            switch self {
            case .draftOnly: String(localized: "Changed only in the draft")
            case .originalOnly: String(localized: "Changed only in the original")
            case .sameChange: String(localized: "Same change on both sides")
            case .bothChanged: String(localized: "Different changes in this region")
            }
        }
    }

    struct Region: Equatable, Sendable {
        let opened: NSRange
        let original: NSRange
        let draft: NSRange
        let origin: Origin
    }

    case regions([Region])
    case differentFormat, inputLimit, regionLimit, reorderedLines

    static func canRetain(_ document: TextDocumentValue) -> Bool {
        document.encoded.count <= maximumBytes && document.lines <= maximumLines
    }

    var caption: String {
        switch self {
        case .regions(let regions) where regions.isEmpty:
            String(localized: "Neither side changed since the draft was created.")
        case .regions(let regions):
            Self.summarize(regions)
        case .differentFormat:
            String(localized: "Changes since opening are unavailable because the text format changed.")
        case .inputLimit, .regionLimit:
            String(localized: "This comparison exceeds the limit for changes since opening.")
        case .reorderedLines:
            String(localized: "Changes since opening are unavailable because lines were reordered.")
        }
    }

    func origin(for change: EditorComparisonChange) -> Origin? {
        region(for: change)?.origin
    }

    func region(for change: EditorComparisonChange) -> Region? {
        guard case .regions(let regions) = self else { return nil }
        func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
            outer.location <= inner.location && NSMaxRange(inner) <= NSMaxRange(outer)
        }
        var result: Region?
        for region in regions where contains(region.original, change.beforeRange) && contains(region.draft, change.currentRange) {
            guard result == nil else { return nil }
            result = region
        }
        return result
    }

    static func prepare(opened: TextDocumentValue, original: TextDocumentValue, draft: TextDocumentValue,
                        originalIndex: EditorLineIndex, draftIndex: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) throws -> Self {
        try check(cancelled)
        guard [opened, original, draft].allSatisfy(canRetain) else { return .inputLimit }
        guard opened.format == original.format, opened.format == draft.format else { return .differentFormat }

        let base = try Side(opened.text, index: EditorLineIndex(opened.text), cancelled: cancelled)
        let remote = try Side(original.text, index: originalIndex, cancelled: cancelled)
        let local = try Side(draft.text, index: draftIndex, cancelled: cancelled)
        // An anchor must occur exactly once on every side and in the same order.
        // Repeated lines stay together until another such anchor is available.
        let end = (base: base.keys.count, remote: remote.keys.count, local: local.keys.count)
        var cursor = (base: 0, remote: 0, local: 0)
        var regions: [Region] = []
        for line in 0...end.base {
            if line.isMultiple(of: 64) { try check(cancelled) }
            let next: (base: Int, remote: Int, local: Int)
            if line == end.base {
                next = end
            } else {
                let key = base.keys[line]
                guard base.uniquePosition[key] == line, let remoteLine = remote.uniquePosition[key],
                      let localLine = local.uniquePosition[key], remoteLine >= 0, localLine >= 0 else { continue }
                next = (line, remoteLine, localLine)
            }
            guard next.base >= cursor.base, next.remote >= cursor.remote,
                  next.local >= cursor.local else { return .reorderedLines }
            let baseRange = base.range(cursor.base..<next.base)
            let originalRange = remote.range(cursor.remote..<next.remote)
            let draftRange = local.range(cursor.local..<next.local)
            if baseRange.length != 0 || originalRange.length != 0 || draftRange.length != 0,
               let origin = classify(base.bytes(baseRange), original: remote.bytes(originalRange), draft: local.bytes(draftRange)) {
                guard regions.count < maximumRegions else { return .regionLimit }
                regions.append(.init(opened: baseRange, original: originalRange, draft: draftRange, origin: origin))
            }
            cursor = (next.base + 1, next.remote + 1, next.local + 1)
        }
        try check(cancelled)
        return .regions(regions)
    }

    private static func classify(_ opened: Data, original: Data, draft: Data) -> Origin? {
        if draft == original { return draft == opened ? nil : .sameChange }
        if draft == opened { return .originalOnly }
        if original == opened { return .draftOnly }
        return .bothChanged
    }

    private static func summarize(_ regions: [Region]) -> String {
        var counts: [Origin: Int] = [:]
        for region in regions { counts[region.origin, default: 0] += 1 }
        let draft = counts[.draftOnly, default: 0]
        let original = counts[.originalOnly, default: 0]
        let same = counts[.sameChange, default: 0]
        let both = counts[.bothChanged, default: 0]
        return String(localized: "Since opening · \(draft) draft only · \(original) original only · \(same) same · \(both) different on both sides")
    }

    private struct Side {
        let index: EditorLineIndex
        let text: NSString
        let keys: [Data]
        let uniquePosition: [Data: Int]

        init(_ value: String, index: EditorLineIndex, cancelled: @Sendable () -> Bool) throws {
            let text = value as NSString
            var keys: [Data] = []
            var positions: [Data: Int] = [:]
            for line in 0..<index.contentLineCount {
                if line.isMultiple(of: 64) { try EditorDraftChanges.check(cancelled) }
                let start = index.starts[line]
                let end = line + 1 < index.starts.count ? index.starts[line + 1] : index.length
                let key = Data(text.substring(with: .init(location: start, length: end - start)).utf8)
                positions[key] = positions[key] == nil ? line : -1
                keys.append(key)
            }
            self.index = index
            self.text = text
            self.keys = keys
            self.uniquePosition = positions
        }

        func range(_ lines: Range<Int>) -> NSRange {
            let start = lines.lowerBound < keys.count ? index.starts[lines.lowerBound] : index.length
            let end = lines.upperBound < keys.count ? index.starts[lines.upperBound] : index.length
            return .init(location: start, length: end - start)
        }

        func bytes(_ range: NSRange) -> Data {
            Data(text.substring(with: range).utf8)
        }
    }

    private static func check(_ cancelled: @Sendable () -> Bool) throws {
        if cancelled() { throw CancellationError() }
    }
}
