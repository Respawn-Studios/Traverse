import Foundation
@testable import LocalStorage
import Testing

@Suite struct InlineWebAssemblyTests {
    private static let header: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]

    @Test func readsStandardOrderAndQuotesAnExportName() throws {
        let name = Array("run\n\u{202e}".utf8)
        let exports = [UInt8(1), UInt8(name.count)] + name + [0, 0]
        let sections: [UInt8] = [13, 1, 0, 6, 1, 0, 7, UInt8(exports.count)] + exports
            + [12, 1, 0, 10, 1, 0, 11, 1, 0]
        let summary = try preview(Self.header + sections)
        #expect(summary.contains("Tags  •  1 byte  •  offset 10\nGlobals"))
        #expect(summary.contains("Data count  •  1 byte"))
        #expect(summary.contains("\"run\\u{a}\\u{202e}\"  •  function index 0"))
    }

    @Test func skipsLargePayloadsAndAcceptsPaddedLengths() throws {
        let extent = 128 << 20
        let prefix = Self.header + [0, 0x80, 0x80, 0x80, 0x40, 0] // 128 MiB custom section including an empty name.
        var reads: [Int] = []
        let summary = try InlineWebAssembly.summary(byteCount: 13 + extent, check: {}) { offset, count in
            reads.append(count)
            return Array(prefix[offset..<(offset + count)])
        }
        #expect(reads == [8, 6])
        #expect(summary.contains("Custom  •  134217728 bytes  •  offset 13"))
        #expect(try preview(Self.header + [0, 0x81, 0x00, 0]).contains("Custom  •  1 byte"))
    }

    @Test func boundsTheLengthOfAnExportLabel() throws {
        let name = Array(repeating: UInt8(10), count: 257)
        let exports: [UInt8] = [1, 0x81, 0x02] + name + [0, 0]
        let summary = try preview(Self.header + [7, 0x86, 0x02] + exports)
        #expect(summary.contains("Export name · 257 bytes  •  function index 0"))
    }

    @Test(arguments: [
        [UInt8(1)], [1, 0x80, 0x80, 0x80, 0x80, 0x10], [1, 4, 0], [14, 1, 0],
        [1, 1, 0, 1, 1, 0], [10, 1, 0, 12, 1, 0], [7, 3, 1, 0, 0], [7, 2, 0, 0]
    ])
    func rejectsOutOfRangeAndMisorderedLayouts(_ sections: [UInt8]) {
        #expect(throws: InlineWebAssembly.Failure.layout) { try preview(Self.header + sections) }
    }

    @Test func limitsSectionCountAndHonorsCancellation() {
        #expect(throws: InlineWebAssembly.Failure.limit) {
            try preview(Self.header + Array(repeating: [UInt8(0), 1, 0], count: 129).flatMap { $0 })
        }
        #expect(throws: InlineWebAssembly.Failure.unsupportedVersion) {
            try preview(Array(Self.header.prefix(4)) + [0x0d, 0, 1, 0])
        }
        #expect(throws: CancellationError.self) {
            try InlineWebAssembly.summary(byteCount: 8, check: { throw CancellationError() }) { _, _ in
                Issue.record("A stopped preview should not read any bytes.")
                return []
            }
        }
    }

    private func preview(_ bytes: [UInt8]) throws -> String {
        try InlineWebAssembly.summary(byteCount: bytes.count, check: {}) { offset, count in
            Array(bytes[offset..<(offset + count)])
        }
    }
}
