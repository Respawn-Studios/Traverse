import Compression
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import Foundation

/// A standalone RFC 7932 stream for inline text. Keep the full input and
/// output bounded before entering the system decoder.
enum InlineBrotliText {
    static func decode(_ packed: Data, maximumBytes: Int, check: () throws -> Void) throws -> Data {
        // RFC 7932 reserves this seven-bit prefix. Extensions using a larger
        // history window or a shared dictionary are outside this Preview.
        guard let header = packed.first, header & 0x7F != 0x11 else { throw TAROutputStream.Failure.mismatch }
        do {
            return try BoundedCompressionStream.decode(packed, algorithm: COMPRESSION_BROTLI,
                                                       maximumBytes: maximumBytes, check: check)
        } catch BoundedCompressionStream.Failure.limit {
            throw TAROutputStream.Failure.limit
        } catch BoundedCompressionStream.Failure.invalid {
            throw TAROutputStream.Failure.mismatch
        }
    }
}

/// Decode one exact stream from a caller-bounded in-memory input.
package enum BoundedCompressionStream {
    package enum Failure: Error { case limit, invalid }

    package static func decode(_ packed: Data, algorithm: compression_algorithm, maximumBytes: Int,
                       check: () throws -> Void) throws -> Data {
        var bytes = Data(count: maximumBytes + 1)
        let written = try packed.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            try bytes.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                guard let source = input.bindMemory(to: UInt8.self).baseAddress,
                      let destination = output.bindMemory(to: UInt8.self).baseAddress else {
                    throw Failure.invalid
                }
                try check()
                var stream = compression_stream(dst_ptr: destination, dst_size: output.count,
                    src_ptr: source, src_size: input.count, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
                    throw Failure.invalid
                }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = source
                stream.src_size = input.count
                stream.dst_ptr = destination
                stream.dst_size = output.count
                for _ in 0..<256 {
                    let priorInput = stream.src_size, priorOutput = stream.dst_size
                    let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    try check()
                    guard stream.dst_size > 0 else { throw Failure.limit }
                    if status == COMPRESSION_STATUS_END {
                        guard stream.src_size == 0 else { throw Failure.invalid }
                        return output.count - stream.dst_size
                    }
                    guard status == COMPRESSION_STATUS_OK, stream.src_size < priorInput || stream.dst_size < priorOutput else {
                        throw Failure.invalid
                    }
                }
                throw Failure.limit
            }
        }
        return bytes.prefix(written)
    }
}
