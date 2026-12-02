import Foundation

/// Shared physical records for JSON Lines validation and structure preview.
/// A terminal LF or CRLF closes the previous record; an empty interior line
/// is a record with missing content.
struct JSONLineRecords {
    struct Record {
        let bytes: [UInt8]
        let line: Int
        let utf16Offset: Int

        func reader(cancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) throws -> JSONCheckReader {
            if let carriageReturn = bytes.firstIndex(of: 13) {
                throw JSONCheckSyntax(offset: carriageReturn, message: "Use a line feed between JSON values.")
            }
            guard bytes.contains(where: { $0 != 9 && $0 != 32 }) else {
                throw JSONCheckSyntax(offset: 0, message: "Add a JSON value or remove this blank line.")
            }
            return JSONCheckReader(bytes, allowsComments: false, cancelled: cancelled)
        }
    }

    private let bytes: [UInt8]
    private var start = 0
    private var number = 1
    private var utf16Offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func next() -> Record? {
        guard start < bytes.count else { return nil }
        let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
        let terminated = end < bytes.count
        let contentEnd = terminated && end > start && bytes[end - 1] == 13 ? end - 1 : end
        let record = Record(bytes: Array(bytes[start..<contentEnd]), line: number, utf16Offset: utf16Offset)
        utf16Offset += String(decoding: bytes[start..<end], as: UTF8.self).utf16.count + (terminated ? 1 : 0)
        start = end + (terminated ? 1 : 0)
        number += 1
        return record
    }
}
