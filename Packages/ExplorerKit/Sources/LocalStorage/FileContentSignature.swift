import Foundation

/// A recognizable file header. This is format identification for Preview.
/// It confers no parsing, launch, extraction, or mutation permission.
struct FileContentSignature: Equatable, Sendable {
    let name: String
    let suggestedExtension: String?

    static let sampleBytes = 576

    static func identify(_ sample: Data, byteCount: Int64) -> Self? {
        let bytes = [UInt8](sample.prefix(sampleBytes))
        func has(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            guard bytes.count >= offset + signature.count else { return false }
            return bytes[offset..<(offset + signature.count)].elementsEqual(signature)
        }
        func text(_ signature: String, at offset: Int = 0) -> Bool { has(Array(signature.utf8), at: offset) }
        func kind(_ name: String, _ suffix: String? = nil) -> Self {
            .init(name: name, suggestedExtension: suffix)
        }

        if text("%PDF-"), byteCount >= 8 { return kind("PDF document", "pdf") }
        if has([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10]), text("IHDR", at: 12) { return kind("PNG image", "png") }
        if has([0xff, 0xd8, 0xff]), byteCount >= 4 { return kind("JPEG image", "jpg") }
        if text("GIF87a") || text("GIF89a"), byteCount >= 13 { return kind("GIF image", "gif") }
        if (has([0x49, 0x49, 0x2a, 0]) || has([0x4d, 0x4d, 0, 0x2a])), byteCount >= 8 { return kind("TIFF image", "tiff") }
        if (has([0x49, 0x49, 0x2b, 0]) || has([0x4d, 0x4d, 0, 0x2b])), byteCount >= 16 { return kind("BigTIFF image", "tiff") }
        if text("8BPS"), has([0, 1], at: 4), byteCount >= 26 { return kind("Photoshop document", "psd") }
        if text("8BPS"), has([0, 2], at: 4), byteCount >= 26 { return kind("Photoshop large document", "psb") }
        if text("BM"), byteCount >= 26, has([0, 0, 0, 0], at: 6) { return kind("BMP image", "bmp") }
        if text("icns"), byteCount >= 8 { return kind("Apple icon", "icns") }
        if has([0, 0, 1, 0]), bytes.count >= 6, bytes[4] != 0 || bytes[5] != 0, byteCount >= 22 {
            return kind("Windows icon", "ico")
        }
        if text("RIFF"), bytes.count >= 12 {
            if text("WEBP", at: 8) { return kind("WebP image", "webp") }
            if text("WAVE", at: 8) { return kind("WAVE audio", "wav") }
            if text("AVI ", at: 8) { return kind("AVI video", "avi") }
        }
        if text("FORM"), bytes.count >= 12, text("AIFF", at: 8) || text("AIFC", at: 8) { return kind("AIFF audio", "aiff") }
        if let media = isoMedia(bytes) { return media }
        if text("fLaC"), byteCount >= 8 { return kind("FLAC audio", "flac") }
        if text("OggS"), has([0], at: 4), byteCount >= 27 { return kind("Ogg media", "ogg") }
        if text("MThd"), has([0, 0, 0, 6], at: 4), byteCount >= 14 { return kind("MIDI music", "mid") }

        if (has([0x50, 0x4b, 3, 4]) && byteCount >= 30) || (has([0x50, 0x4b, 5, 6]) && byteCount >= 22) {
            // Office, EPUB and many other formats share this container.
            return kind("ZIP container")
        }
        if has([0x1f, 0x8b, 8]), byteCount >= 18 { return kind("gzip stream", "gz") }
        if text("BZh"), bytes.count >= 4, (49...57).contains(bytes[3]), byteCount >= 14 { return kind("bzip2 stream", "bz2") }
        if has([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0]), byteCount >= 24 { return kind("XZ stream", "xz") }
        if has([0x28, 0xb5, 0x2f, 0xfd]), byteCount >= 6 { return kind("Zstandard stream", "zst") }
        if has([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c]), byteCount >= 32 { return kind("7-Zip archive", "7z") }
        if (text("Rar!\u{1a}\u{07}\0") || text("Rar!\u{1a}\u{07}\u{01}\0")), byteCount >= 14 { return kind("RAR archive", "rar") }
        if text("ustar\0", at: 257) || text("ustar ", at: 257), byteCount >= 512 { return kind("TAR archive", "tar") }

        if text("SQLite format 3\0"), byteCount >= 100 { return kind("SQLite database", "sqlite") }
        if text("bplist00"), byteCount >= 40 { return kind("Binary property list", "plist") }
        if text("{\u{005c}rtf"), bytes.count >= 6, (48...57).contains(bytes[5]) { return kind("Rich Text Format document", "rtf") }
        if text("\0asm"), has([1, 0, 0, 0], at: 4) { return kind("WebAssembly module", "wasm") }
        if has([0x7f, 0x45, 0x4c, 0x46]), byteCount >= 52 { return kind("ELF binary") }
        if has([0xcf, 0xfa, 0xed, 0xfe]) || has([0xfe, 0xed, 0xfa, 0xcf]), byteCount >= 32 { return kind("Mach-O binary") }
        if has([0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]), byteCount >= 512 {
            return kind("Compound document")
        }
        return nil
    }

    private static func isoMedia(_ bytes: [UInt8]) -> Self? {
        guard bytes.count >= 16, bytes[4..<8].elementsEqual("ftyp".utf8) else { return nil }
        let size = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (16...bytes.count).contains(size), size % 4 == 0 else { return nil }
        let major = String(decoding: bytes[8..<12], as: UTF8.self)
        let brands = [major] + stride(from: 16, to: size, by: 4).map { String(decoding: bytes[$0..<($0 + 4)], as: UTF8.self) }
        if brands.contains(where: { $0 == "avif" || $0 == "avis" }) { return .init(name: "AVIF image", suggestedExtension: "avif") }
        if brands.contains(where: { ["heic", "heix", "hevc", "hevx"].contains($0) }) { return .init(name: "HEIC image", suggestedExtension: "heic") }
        if ["mif1", "msf1"].contains(major) { return .init(name: "HEIF image", suggestedExtension: "heif") }
        if major == "qt  " { return .init(name: "QuickTime movie", suggestedExtension: "mov") }
        if major == "M4A " { return .init(name: "MPEG-4 audio", suggestedExtension: "m4a") }
        if ["mp41", "mp42", "isom", "iso2", "avc1"].contains(major) {
            return .init(name: "MPEG-4 media container", suggestedExtension: nil)
        }
        return nil
    }
}
