import Foundation

enum EditorDelimitedPreview {
    enum Delimiter: UInt8, Sendable {
        case comma = 44, tab = 9
        var name: String { self == .comma ? "CSV" : "TSV" }
    }

    struct CellAddress: Sendable {
        let row: Int
        let column: Int
        let name: String

        init?(_ input: String) {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...12).contains(trimmed.utf8.count), trimmed.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            let bytes = trimmed.uppercased().utf8
            guard let split = bytes.firstIndex(where: { (48...57).contains($0) }), split != bytes.startIndex,
                  bytes[..<split].allSatisfy({ (65...90).contains($0) }),
                  bytes[split...].allSatisfy({ (48...57).contains($0) }),
                  let row = Int(String(decoding: bytes[split...], as: UTF8.self)), row > 0 else { return nil }
            // The address limit keeps the base-26 value within Int on either supported architecture.
            column = bytes[..<split].reduce(0) { $0 * 26 + Int($1 - 64) } - 1
            self.row = row - 1
            name = String(decoding: bytes[..<split], as: UTF8.self) + String(row)
        }

        fileprivate init(row: Int, column: Int) {
            self.row = row
            self.column = column
            var number = column + 1, letters: [UInt8] = []
            while number > 0 {
                number -= 1
                letters.append(UInt8(number % 26 + 65))
                number /= 26
            }
            name = String(decoding: letters.reversed(), as: UTF8.self) + String(row + 1)
        }
    }

    enum CellLocation: Sendable {
        case found(NSRange), unavailable(String)
    }

    enum SelectedCell: Sendable {
        case found(CellAddress), unavailable(String)
    }

    struct CellMatch: Sendable {
        let address: CellAddress
        let range: NSRange
        let isSelected: Bool
    }

    enum MatchingCells: Sendable {
        case matches([CellMatch], limited: Bool), unavailable(String)
    }

    struct Prepared {
        let preview: EditorDocumentPreview
        let check: EditorDiagnosticCheck?
    }

    enum SortPreparation: Sendable {
        case available(PreparedTable), unavailable(String)
    }

    enum TableEdit: Sendable {
        case replacement(EditorIndentationReplacement), unchanged, unavailable(String)
    }

    enum RowCommand: Int, CaseIterable, Sendable {
        case insertAbove, insertBelow, duplicate, moveUp, moveDown, remove

        var title: String {
            switch self {
            case .insertAbove: "Insert Row Above"
            case .insertBelow: "Insert Row Below"
            case .duplicate: "Duplicate Row"
            case .moveUp: "Move Row Up"
            case .moveDown: "Move Row Down"
            case .remove: "Delete Row"
            }
        }

        var completion: String {
            switch self {
            case .insertAbove, .insertBelow: "Inserted a blank row."
            case .duplicate: "Duplicated the row."
            case .moveUp, .moveDown: "Moved the row."
            case .remove: "Deleted the row."
            }
        }

        fileprivate var step: Int? {
            switch self {
            case .moveUp: -1
            case .moveDown: 1
            default: nil
            }
        }
    }

    enum ColumnCommand: Int, CaseIterable, Sendable {
        case insertBefore, insertAfter, duplicate, remove

        var title: String {
            switch self {
            case .insertBefore: "Insert Column Before"
            case .insertAfter: "Insert Column After"
            case .duplicate: "Duplicate Column"
            case .remove: "Delete Column"
            }
        }

        var completion: String {
            switch self {
            case .insertBefore, .insertAfter: "Inserted an empty column."
            case .duplicate: "Duplicated the column."
            case .remove: "Deleted the column."
            }
        }
    }

    enum ColumnPreparation: Sendable {
        case available(SelectedColumn), unavailable(String)
    }

    struct PreparedTable: Sendable {
        fileprivate let text: String
        fileprivate let delimiter: Delimiter
        fileprivate let records: [Record]

        var firstRowValues: [String] {
            records[0].cells.map { value in
                let visible = EditorDelimitedPreview.visibleCell(value)
                guard !visible.isEmpty else { return "Empty first cell" }
                return visible.count > 64 ? String(visible.prefix(64)) + "…" : visible
            }
        }

        func sort(column: Int, ascending: Bool, keepsFirstRow: Bool, selection: NSRange,
                  cancelled: () -> Bool) -> TableEdit? {
            guard !cancelled() else { return nil }
            guard records[0].cells.indices.contains(column) else { return .unavailable("Choose a column to sort.") }
            let first = keepsFirstRow ? 1 : 0
            let locale = Locale(identifier: "en_US_POSIX")
            let sorted = records.indices.dropFirst(first).sorted { left, right in
                let order = records[left].cells[column].compare(records[right].cells[column],
                    options: [.numeric, .caseInsensitive], locale: locale)
                if order == .orderedSame { return left < right }
                return ascending ? order == .orderedAscending : order == .orderedDescending
            }
            let order = Array(records.indices.prefix(first)) + sorted
            guard order != Array(records.indices) else { return .unchanged }

            let bytes = Array(text.utf8)
            let fullRange = NSRange(location: 0, length: text.utf16.count)
            let selectedBytes = (selection == fullRange ? nil : Range(selection, in: text)).map { range in
                let utf8 = text.utf8
                return utf8.distance(from: utf8.startIndex, to: range.lowerBound)..<utf8.distance(from: utf8.startIndex, to: range.upperBound)
            }
            var newSelection = selection == fullRange ? fullRange : NSRange(location: 0, length: 0)
            var newRanges: [Range<Int>] = []
            var result: [UInt8] = []
            result.reserveCapacity(bytes.count)
            for (slot, index) in order.enumerated() {
                if cancelled() { return nil }
                let row = records[index].bytes
                if let selectedBytes, row.lowerBound <= selectedBytes.lowerBound, selectedBytes.lowerBound <= row.upperBound {
                    let start = String(decoding: result, as: UTF8.self).utf16.count
                        + String(decoding: bytes[row.lowerBound..<selectedBytes.lowerBound], as: UTF8.self).utf16.count
                    newSelection = .init(location: start, length: selectedBytes.upperBound <= row.upperBound ? selection.length : 0)
                }
                newRanges.append(result.count..<(result.count + row.count))
                result.append(contentsOf: bytes[row])
                // Keep each separator in its original slot, including the final line ending.
                let nextStart = slot + 1 == records.count ? bytes.count : records[slot + 1].bytes.lowerBound
                result.append(contentsOf: bytes[records[slot].bytes.upperBound..<nextStart])
            }
            let sortedText = String(decoding: result, as: UTF8.self)
            guard let verified = EditorDelimitedPreview.scan(sortedText, delimiter: delimiter, cancelled: cancelled) else { return nil }
            guard case .rows(let sortedRecords) = verified, sortedRecords.map(\.bytes) == newRanges else {
                return .unavailable("These line endings would change the number of rows. Use one line ending style and end the draft with a line break, then try again.")
            }
            return .replacement(.init(range: fullRange, text: sortedText, selection: newSelection))
        }
    }

    struct SelectedColumn: Sendable {
        let address: CellAddress
        fileprivate let table: PreparedTable
        fileprivate let fields: [[Range<Int>]]
        fileprivate let selection: NSRange
        fileprivate let selectedByteOffset: Int

        var headingValues: [String] { table.firstRowValues }
        var heading: String { table.records[0].cells[address.column] }
        var rowCount: Int { table.records.count }

        func move(to destination: Int, cancelled: () -> Bool) -> TableEdit? {
            guard !cancelled() else { return nil }
            var order = Array(table.records[0].cells.indices)
            guard order.indices.contains(destination) else { return .unavailable("Choose a destination column.") }
            guard destination != address.column else { return .unchanged }
            order.insert(order.remove(at: address.column), at: destination)
            return replacingColumns(order.map(Optional.some), selecting: destination, retainingSelection: true, cancelled: cancelled)
        }

        func acceptsHeading(_ name: String) -> Bool {
            !name.utf8.elementsEqual(heading.utf8) && !name.trimmingCharacters(in: .whitespaces).isEmpty
                && name.utf8.count <= EditorDelimitedPreview.maximumFieldBytes
                && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }

        func renameHeading(to name: String, cancelled: () -> Bool) -> TableEdit? {
            guard !cancelled() else { return nil }
            guard !name.utf8.elementsEqual(heading.utf8) else { return .unchanged }
            guard acceptsHeading(name) else { return .unavailable("Enter a name on one line, up to 2 KiB.") }
            let spelled: String
            if table.delimiter == .comma, name.contains(",") || name.contains("\"") {
                spelled = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            } else { spelled = name }
            let bytes = Array(table.text.utf8)
            let field = fields[0][address.column]
            guard bytes.count - field.count + spelled.utf8.count <= EditorDocumentPreview.maximumBytes
            else { return .unavailable(EditorDelimitedPreview.limit) }
            let result = String(decoding: bytes[..<field.lowerBound] + Array(spelled.utf8) + bytes[field.upperBound...], as: UTF8.self)
            guard let checked = EditorDelimitedPreview.scan(result, delimiter: table.delimiter, cancelled: cancelled) else { return nil }
            var expected = table.records.map(\.cells)
            expected[0][address.column] = name
            guard case .rows(let records) = checked, records.map(\.cells) == expected else {
                return .unavailable("This name would change how the other cells are read.")
            }
            let location = String(decoding: bytes[..<field.lowerBound], as: UTF8.self).utf16.count
            let replaced = String(decoding: bytes[field], as: UTF8.self).utf16.count
            return .replacement(.init(range: .init(location: location, length: replaced), text: spelled,
                selection: .init(location: location, length: spelled.utf16.count)))
        }

        fileprivate func edit(_ command: ColumnCommand, cancelled: () -> Bool) -> TableEdit? {
            var order = table.records[0].cells.indices.map(Optional.some)
            let destination: Int
            switch command {
            case .insertBefore:
                destination = address.column
                order.insert(nil, at: destination)
            case .insertAfter, .duplicate:
                destination = address.column + 1
                order.insert(command == .duplicate ? address.column : nil, at: destination)
            case .remove:
                guard order.count > 1 else { return .unavailable("Keep at least one column in the table.") }
                order.remove(at: address.column)
                destination = min(address.column, order.count - 1)
            }
            return replacingColumns(order, selecting: destination, retainingSelection: command == .duplicate, cancelled: cancelled)
        }

        private func replacingColumns(_ order: [Int?], selecting destination: Int, retainingSelection: Bool,
                                      cancelled: () -> Bool) -> TableEdit? {
            let original = Array(table.text.utf8)
            var updated = [UInt8]()
            updated.reserveCapacity(original.count)
            var newSelectionByte = 0
            for row in table.records.indices {
                if cancelled() { return nil }
                for (index, field) in order.enumerated() {
                    if index != 0 { updated.append(table.delimiter.rawValue) }
                    if row == address.row, index == destination {
                        newSelectionByte = updated.count + (retainingSelection ? selectedByteOffset : 0)
                    }
                    if let field { updated.append(contentsOf: original[fields[row][field]]) }
                }
                let end = row + 1 == table.records.count ? original.count : table.records[row + 1].bytes.lowerBound
                updated.append(contentsOf: original[table.records[row].bytes.upperBound..<end])
                guard updated.count <= EditorDocumentPreview.maximumBytes else { return .unavailable(EditorDelimitedPreview.limit) }
            }
            guard updated != original else { return .unchanged }
            let movedText = String(decoding: updated, as: UTF8.self)
            guard let verified = EditorDelimitedPreview.scan(movedText, delimiter: table.delimiter, cancelled: cancelled) else { return nil }
            guard case .rows(let movedRecords) = verified, movedRecords.count == rowCount,
                  zip(movedRecords, table.records).allSatisfy({ moved, original in
                      moved.cells == order.map { field in field.map { original.cells[$0] } ?? "" }
                  }) else {
                return .unavailable("This column edit would change how the other cells or rows are read.")
            }
            let location = String(decoding: updated[..<newSelectionByte], as: UTF8.self).utf16.count
            return .replacement(.init(range: NSRange(location: 0, length: table.text.utf16.count), text: movedText,
                                      selection: .init(location: location, length: retainingSelection ? selection.length : 0)))
        }
    }

    fileprivate struct Record: Sendable {
        let line: Int
        let bytes: Range<Int>
        let cells: [String]

        var previewBlock: EditorDocumentPreview.Block {
            var spans: [EditorDocumentPreview.Span] = []
            for (index, value) in cells.enumerated() {
                if index != 0 { spans.append(.columnSeparator) }
                spans.append(.init(text: EditorDelimitedPreview.visibleCell(value)))
            }
            return .init(kind: .tableRow(header: false, table: 0), sourceLine: line, listDepth: 0,
                         quoteDepth: 0, listMarker: nil, spans: spans)
        }
    }

    private enum Scan {
        case rows([Record]), malformed(line: Int, reason: String), limited
    }

    private enum Field {
        case start, plain, quoted(startLine: Int), closed(startLine: Int)
    }

    private static let maximumColumns = 12
    private static let maximumFieldBytes = 2 << 10
    private static let limit = "Table commands support up to 12 columns, 2 KiB per cell and 4,096 rendered sections."

    static func locateCell(_ address: CellAddress, in text: String, delimiter: Delimiter,
                           cancelled: () -> Bool) -> CellLocation? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .unavailable("Go to Cell supports drafts up to 128 KiB.")
        }
        var selectedBytes: Range<Int>?
        guard let result = scan(text, delimiter: delimiter, observeCell: { row, column, range in
            if address.row == row, address.column == column { selectedBytes = range }
        }, cancelled: cancelled) else { return nil }
        switch result {
        case .rows:
            guard let selectedBytes else { return .unavailable("Cell \(address.name) is outside the table.") }
            let textBytes = text.utf8
            let start = textBytes.index(textBytes.startIndex, offsetBy: selectedBytes.lowerBound)
            let end = textBytes.index(start, offsetBy: selectedBytes.count)
            let location = String(decoding: textBytes[..<start], as: UTF8.self).utf16.count
            let length = String(decoding: textBytes[start..<end], as: UTF8.self).utf16.count
            return .found(NSRange(location: location, length: length))
        case .malformed(_, let reason): return .unavailable(reason)
        case .limited: return .unavailable(limit)
        }
    }

    static func addressOfCell(containing selection: NSRange, in text: String, delimiter: Delimiter,
                              cancelled: () -> Bool) -> SelectedCell? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return .unavailable(limit) }
        let placement = "Place the caret or selection within one table cell."
        guard let range = Range(selection, in: text) else { return .unavailable(placement) }
        let bytes = text.utf8
        let start = bytes.distance(from: bytes.startIndex, to: range.lowerBound)
        let end = bytes.distance(from: bytes.startIndex, to: range.upperBound)
        var address: CellAddress?
        guard let result = scan(text, delimiter: delimiter, observeCell: { row, column, range in
            if range.lowerBound <= start && end <= range.upperBound {
                address = .init(row: row, column: column)
            }
        }, cancelled: cancelled) else { return nil }
        switch result {
        case .rows: return address.map(SelectedCell.found) ?? .unavailable(placement)
        case .malformed(_, let reason): return .unavailable(reason)
        case .limited: return .unavailable(limit)
        }
    }

    static func matchingCells(containing selection: NSRange, in text: String, delimiter: Delimiter,
                              cancelled: () -> Bool) -> MatchingCells? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return .unavailable(limit) }
        let placement = "Place the caret or selection within one table cell."
        guard let bounds = Range(selection, in: text) else { return .unavailable(placement) }

        let utf8 = text.utf8
        let low = utf8.distance(from: utf8.startIndex, to: bounds.lowerBound)
        let high = utf8.distance(from: utf8.startIndex, to: bounds.upperBound)
        var selected: CellAddress?
        var fields: [[Range<Int>]] = []
        guard let parsed = scan(text, delimiter: delimiter, observeCell: { row, column, range in
            if row == fields.count { fields.append([]) }
            fields[row].append(range)
            if range.lowerBound <= low, high <= range.upperBound {
                selected = .init(row: row, column: column)
            }
        }, cancelled: cancelled) else { return nil }
        switch parsed {
        case .malformed(_, let reason): return .unavailable(reason)
        case .limited: return .unavailable(limit)
        case .rows(let records):
            guard let selected else { return .unavailable(placement) }
            let column = selected.column
            let value = records[selected.row].cells[column]
            let data = Array(utf8)
            var matches: [CellMatch] = []
            var byteOffset = 0, textOffset = 0
            for (index, record) in records.enumerated() {
                if cancelled() { return nil }
                guard record.cells.indices.contains(column), record.cells[column].utf8.elementsEqual(value.utf8) else { continue }
                if matches.count == 128 { return .matches(matches, limited: true) }
                let field = fields[index][column]
                let start = textOffset + String(decoding: data[byteOffset..<field.lowerBound], as: UTF8.self).utf16.count
                let length = String(decoding: data[field], as: UTF8.self).utf16.count
                matches.append(.init(address: .init(row: index, column: column),
                                     range: .init(location: start, length: length), isSelected: index == selected.row))
                byteOffset = field.upperBound
                textOffset = start + length
            }
            return .matches(matches, limited: false)
        }
    }

    private static func visibleCell(_ text: String) -> String {
        text.replacingOccurrences(of: "\t", with: "⇥").replacingOccurrences(of: "\n", with: "↵")
    }

    static func prepare(_ text: String, delimiter: Delimiter, checking index: EditorLineIndex? = nil,
                        cancelled: () -> Bool) -> Prepared? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .init(preview: .unavailable("\(delimiter.name) Preview supports drafts up to 128 KiB."),
                         check: .unavailable("Check a \(delimiter.name) draft of 128 KiB or less."))
        }
        guard let result = scan(text, delimiter: delimiter, cancelled: cancelled) else { return nil }
        let preview: EditorDocumentPreview = switch result {
        case .rows(let rows): .document(rows.map(\.previewBlock))
        case .malformed(_, let reason): .unavailable(reason)
        case .limited: .unavailable(limit)
        }
        let check = index.map { Self.check(result, lines: $0, cancelled: cancelled) }
        guard !cancelled() else { return nil }
        return .init(preview: preview, check: check)
    }

    static func check(_ text: String, delimiter: Delimiter) throws -> EditorDiagnosticCheck {
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .unavailable("Check a \(delimiter.name) draft of 128 KiB or less.")
        }
        guard let result = scan(text, delimiter: delimiter, cancelled: { Task.isCancelled }) else { throw CancellationError() }
        let check = Self.check(result, lines: EditorLineIndex(text), cancelled: { Task.isCancelled })
        try Task.checkCancellation()
        return check
    }

    static func prepareSort(_ text: String, delimiter: Delimiter, cancelled: () -> Bool) -> SortPreparation? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .unavailable("Sort a \(delimiter.name) draft of 128 KiB or less.")
        }
        guard let result = scan(text, delimiter: delimiter, cancelled: cancelled) else { return nil }
        switch result {
        case .limited: return .unavailable("Sort supports up to 12 columns, 2 KiB per cell and 4,096 rendered sections.")
        case .malformed(_, let reason): return .unavailable(reason)
        case .rows(let records):
            guard records.count >= 2 else { return .unavailable("Add at least two rows to sort this table.") }
            let columns = records[0].cells.count
            if let row = records.first(where: { $0.cells.count != columns }) {
                return .unavailable("The row on line \(row.line) has a different number of columns. Run Check to review it.")
            }
            return .available(.init(text: text, delimiter: delimiter, records: records))
        }
    }

    static func editRow(_ command: RowCommand, in text: String, delimiter: Delimiter, selection: NSRange,
                        cancelled: () -> Bool) -> TableEdit? {
        guard !cancelled() else { return nil }
        let maximumBytes = EditorDocumentPreview.maximumBytes
        guard text.utf8.count <= maximumBytes else { return .unavailable("Edit rows in a \(delimiter.name) draft of 128 KiB or less.") }
        let placement = "Place the caret or selection within one table row."
        guard let bounds = Range(selection, in: text) else { return .unavailable(placement) }
        let utf8 = text.utf8
        let lower = utf8.distance(from: utf8.startIndex, to: bounds.lowerBound)
        let upper = utf8.distance(from: utf8.startIndex, to: bounds.upperBound)
        guard let parsed = scan(text, delimiter: delimiter, cancelled: cancelled) else { return nil }
        let records: [Record]
        switch parsed {
        case .limited: return .unavailable(limit)
        case .malformed(_, let reason): return .unavailable(reason)
        case .rows(let rows): records = rows
        }
        guard let index = records.firstIndex(where: { $0.bytes.lowerBound <= lower && upper <= $0.bytes.upperBound }) else {
            return .unavailable(placement)
        }
        let row = records[index]
        let columns = records[0].cells.count
        if let uneven = records.first(where: { $0.cells.count != columns }) {
            return .unavailable("The row on line \(uneven.line) has a different number of columns. Run Check to review it.")
        }
        let bytes = Array(utf8)
        if let step = command.step {
            let other = index + step
            guard records.indices.contains(other) else {
                return .unavailable(step < 0 ? "This is the first row." : "This is the last row.")
            }
            let first = min(index, other), second = max(index, other)
            let earlier = records[first].bytes, later = records[second].bytes
            let separator = bytes[earlier.upperBound..<later.lowerBound]
            let reordered = bytes[later] + separator + bytes[earlier]
            let span = earlier.lowerBound..<later.upperBound
            guard !reordered.elementsEqual(bytes[span]) else { return .unchanged }

            var expected = records.map(\.bytes)
            let secondStart = span.lowerBound + later.count + separator.count
            expected[first] = span.lowerBound..<(span.lowerBound + later.count)
            expected[second] = secondStart..<span.upperBound
            let edited = String(decoding: bytes[..<span.lowerBound] + reordered + bytes[span.upperBound...], as: UTF8.self)
            guard let verified = scan(edited, delimiter: delimiter, cancelled: cancelled) else { return nil }
            guard case .rows(let rows) = verified, rows.map(\.bytes) == expected else {
                return .unavailable("Moving this row would change how the table is read. Check the draft’s line endings.")
            }
            let location = String(decoding: bytes[..<span.lowerBound], as: UTF8.self).utf16.count
            let offset = String(decoding: bytes[row.bytes.lowerBound..<lower], as: UTF8.self).utf16.count
            let preceding = step > 0 ? String(decoding: bytes[later] + separator, as: UTF8.self).utf16.count : 0
            return .replacement(.init(range: .init(location: location, length: String(decoding: bytes[span], as: UTF8.self).utf16.count),
                text: String(decoding: reordered, as: UTF8.self), selection: .init(location: location + preceding + offset, length: selection.length)))
        }
        let nextStart = index + 1 < records.count ? records[index + 1].bytes.lowerBound : bytes.count
        let ownEnding = bytes[row.bytes.upperBound..<nextStart]
        if command == .remove {
            let prior = index > 0 ? records[index - 1].bytes : nil
            let last = index + 1 == records.count
            // Preserve an unterminated EOF when the previous record can still be read there.
            let start: Int
            if last, ownEnding.isEmpty, let prior, !prior.isEmpty { start = prior.upperBound }
            else { start = row.bytes.lowerBound }
            let span = start..<nextStart
            let edited = String(decoding: bytes[..<span.lowerBound] + bytes[span.upperBound...], as: UTF8.self)
            guard let verified = scan(edited, delimiter: delimiter, cancelled: cancelled) else { return nil }
            var expected = records.map(\.cells)
            expected.remove(at: index)
            guard case .rows(let remaining) = verified, remaining.map(\.cells) == expected else {
                return .unavailable("Deleting this row would change how the other rows are read. Check the line endings.")
            }
            let location = String(decoding: bytes[..<start], as: UTF8.self).utf16.count
            let caretByte = last ? (prior?.lowerBound ?? 0) : start
            let caret = String(decoding: bytes[..<caretByte], as: UTF8.self).utf16.count
            return .replacement(.init(range: .init(location: location,
                length: String(decoding: bytes[span], as: UTF8.self).utf16.count),
                text: "", selection: .init(location: caret, length: 0)))
        }
        let separator: [UInt8]
        if !ownEnding.isEmpty { separator = Array(ownEnding) }
        else if index > 0 { separator = Array(bytes[records[index - 1].bytes.upperBound..<row.bytes.lowerBound]) }
        else { separator = [10] }

        let above = command == .insertAbove
        let newIndex = above ? index : index + 1
        let insertion = above ? row.bytes.lowerBound : nextStart
        let newRow = command == .duplicate ? Array(bytes[row.bytes]) : Array(repeating: delimiter.rawValue, count: columns - 1)
        let needsLeadingEnding = !above && ownEnding.isEmpty
        // An empty one-cell row at EOF needs a terminator to exist in the table.
        let needsTrailingEnding = !needsLeadingEnding || newRow.isEmpty
        let beforeBody = needsLeadingEnding ? separator : []
        let addition = beforeBody + newRow + (needsTrailingEnding ? separator : [])
        guard addition.count <= maximumBytes - bytes.count else { return .unavailable("This row would exceed the 128 KiB table limit.") }

        let newStart = insertion + beforeBody.count
        var expected = records.map(\.bytes)
        for prior in newIndex..<records.count {
            let range = expected[prior]
            expected[prior] = (range.lowerBound + addition.count)..<(range.upperBound + addition.count)
        }
        expected.insert(newStart..<(newStart + newRow.count), at: newIndex)
        let edited = String(decoding: bytes[..<insertion] + addition + bytes[insertion...], as: UTF8.self)
        guard let verified = scan(edited, delimiter: delimiter, cancelled: cancelled) else { return nil }
        guard case .rows(let result) = verified, result.map(\.bytes) == expected else {
            return .unavailable("This row would change how the table is read. Check the draft’s line endings and limits.")
        }
        let location = String(decoding: bytes[..<insertion], as: UTF8.self).utf16.count
        let selectionOffset = command == .duplicate ? String(decoding: bytes[row.bytes.lowerBound..<lower], as: UTF8.self).utf16.count : 0
        let selected = NSRange(location: location + beforeBody.count + selectionOffset,
                               length: command == .duplicate ? selection.length : 0)
        return .replacement(.init(range: .init(location: location, length: 0),
            text: String(decoding: addition, as: UTF8.self), selection: selected))
    }

    static func prepareColumnMove(_ text: String, delimiter: Delimiter, selection: NSRange,
                                  cancelled: () -> Bool) -> ColumnPreparation? {
        prepareColumn(text, delimiter: delimiter, selection: selection, minimumColumns: 2, cancelled: cancelled)
    }

    static func prepareColumnHeading(_ text: String, delimiter: Delimiter, selection: NSRange,
                                     cancelled: () -> Bool) -> ColumnPreparation? {
        prepareColumn(text, delimiter: delimiter, selection: selection, minimumColumns: 1, cancelled: cancelled)
    }

    static func editColumn(_ command: ColumnCommand, in text: String, delimiter: Delimiter, selection: NSRange,
                           cancelled: () -> Bool) -> TableEdit? {
        switch prepareColumn(text, delimiter: delimiter, selection: selection, minimumColumns: 1, cancelled: cancelled) {
        case .available(let column): return column.edit(command, cancelled: cancelled)
        case .unavailable(let message): return .unavailable(message)
        case nil: return nil
        }
    }

    private static func prepareColumn(_ text: String, delimiter: Delimiter, selection: NSRange,
                                      minimumColumns: Int, cancelled: () -> Bool) -> ColumnPreparation? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .unavailable("Edit columns in a \(delimiter.name) draft of 128 KiB or less.")
        }
        let placement = "Place the caret or selection within one table cell."
        guard let bounds = Range(selection, in: text) else { return .unavailable(placement) }
        let bytes = text.utf8
        let low = bytes.distance(from: bytes.startIndex, to: bounds.lowerBound)
        let high = bytes.distance(from: bytes.startIndex, to: bounds.upperBound)
        var selected: (CellAddress, Int)?
        var fields: [[Range<Int>]] = []
        guard let result = scan(text, delimiter: delimiter, observeCell: { row, column, range in
            if row == fields.count { fields.append([]) }
            fields[row].append(range)
            if range.lowerBound <= low, high <= range.upperBound {
                selected = (.init(row: row, column: column), low - range.lowerBound)
            }
        }, cancelled: cancelled) else { return nil }
        switch result {
        case .limited: return .unavailable(limit)
        case .malformed(_, let reason): return .unavailable(reason)
        case .rows(let records):
            guard let first = records.first, first.cells.count >= minimumColumns else {
                return .unavailable(minimumColumns == 2 ? "Add at least two columns to move a column." : placement)
            }
            if let row = records.first(where: { $0.cells.count != first.cells.count }) {
                return .unavailable("The row on line \(row.line) has a different number of columns. Run Check to review it.")
            }
            guard let (address, offset) = selected else { return .unavailable(placement) }
            return .available(.init(address: address, table: .init(text: text, delimiter: delimiter, records: records),
                                    fields: fields, selection: selection, selectedByteOffset: offset))
        }
    }

    private static func check(_ scan: Scan, lines: EditorLineIndex, cancelled: () -> Bool) -> EditorDiagnosticCheck {
        func issue(line: Int, message: String) -> EditorDiagnostic? {
            guard let offset = lines.start(ofLine: line) else { return nil }
            return .init(offset: offset, line: line, column: 1, message: message)
        }
        switch scan {
        case .limited: return .unavailable(limit)
        case .malformed(let line, let reason):
            guard let diagnostic = issue(line: line, message: reason) else { return .unavailable(reason) }
            return .checked(issues: [diagnostic], moreIssues: false)
        case .rows(let rows):
            guard let first = rows.first else { return .checked(issues: [], moreIssues: false) }
            let expected = first.cells.count
            var issues: [EditorDiagnostic] = []
            for row in rows.dropFirst() {
                if cancelled() { break }
                let columns = row.cells.count
                guard columns != expected else { continue }
                guard let next = issue(line: row.line, message: "This row has \(columns) \(columns == 1 ? "column" : "columns"). The first row has \(expected).")
                else { return .unavailable("A row has a different number of columns. Traverse could not find its source line.") }
                if issues.count == 64 { return .checked(issues: issues, moreIssues: true) }
                issues.append(next)
            }
            return .checked(issues: issues, moreIssues: false)
        }
    }

    /// CSV quotes follow the record's byte syntax. TSV has literal quotes and
    /// one record per line. Only the rendered cells replace layout characters.
    private static func scan(_ text: String, delimiter: Delimiter,
                             observeCell: ((Int, Int, Range<Int>) -> Void)? = nil, cancelled: () -> Bool) -> Scan? {
        var records: [Record] = []
        var cells: [String] = []
        var field: [UInt8] = []
        var state = Field.start
        var line = 1, rowStart = 1, rowStartByte = 0, fieldStartByte = 0, remaining = EditorDocumentPreview.maximumRuns
        var followsCR = false

        func finishField(at offset: Int) -> Bool {
            let needed = cells.isEmpty ? 1 : 2
            guard cells.count < maximumColumns, remaining >= needed else { return false }
            observeCell?(records.count, cells.count, fieldStartByte..<offset)
            fieldStartByte = offset + 1
            cells.append(String(decoding: field, as: UTF8.self))
            remaining -= needed
            field.removeAll(keepingCapacity: true)
            state = .start
            return true
        }
        func finishRow(at offset: Int) -> Bool {
            guard finishField(at: offset) else { return false }
            records.append(.init(line: rowStart, bytes: rowStartByte..<offset, cells: cells))
            cells.removeAll(keepingCapacity: true)
            return true
        }
        func hasPendingRow() -> Bool {
            if case .start = state { return !cells.isEmpty }
            return true
        }

        for (offset, byte) in text.utf8.enumerated() {
            if offset.isMultiple(of: 256), cancelled() { return nil }
            if byte == 10, followsCR {
                followsCR = false
                if rowStartByte == offset {
                    rowStartByte += 1
                    fieldStartByte += 1
                }
                continue
            }
            followsCR = byte == 13
            let terminatesLine = byte == 10 || byte == 13
            if case .quoted(let opening) = state {
                if byte == 34 {
                    state = .closed(startLine: opening)
                    continue
                }
                if terminatesLine { line += 1 }
                field.append(terminatesLine ? 10 : byte)
            } else if terminatesLine {
                guard finishRow(at: offset) else { return .limited }
                line += 1
                rowStart = line
                rowStartByte = offset + 1
            } else if byte == delimiter.rawValue {
                guard finishField(at: offset) else { return .limited }
            } else if delimiter == .comma, byte == 34 {
                switch state {
                case .start: state = .quoted(startLine: line)
                case .closed(let opening):
                    state = .quoted(startLine: opening)
                    field.append(byte)
                default: return .malformed(line: line, reason: "A quote appears inside an unquoted CSV field on line \(line).")
                }
            } else {
                if case .closed = state {
                    return .malformed(line: line, reason: "Expected a comma or line break after the quoted CSV field on line \(line).")
                }
                state = .plain
                field.append(byte)
            }
            guard field.count <= maximumFieldBytes else { return .limited }
        }
        guard !cancelled() else { return nil }
        if case .quoted(let opening) = state {
            return .malformed(line: opening, reason: "A CSV field opened on line \(opening) is missing its closing quote.")
        }
        if hasPendingRow(), !finishRow(at: text.utf8.count) { return .limited }
        return .rows(records)
    }
}
