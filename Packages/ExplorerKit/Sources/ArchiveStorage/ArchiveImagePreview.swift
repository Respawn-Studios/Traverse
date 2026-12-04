import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ArchiveImagePreviewFailure: Error, Sendable { case invalidImage, dimensionsTooLarge }

/// One bounded raster result for an image or one PDF page. The
/// presentation receives pixels and page metadata rather than the input bytes.
public struct ArchiveImagePreview: Sendable {
    public static let maximumSourceBytes: UInt64 = 16 << 20
    internal static let maximumPackedBytes: UInt64 = 24 << 20
    private static let maximumImagePixels = 32_000_000
    private static let maximumPreviewSide = 2_048
    public let image: CGImage
    public let width: Int, height: Int
    public let showsFirstFrame: Bool
    public let pdfPageCount: Int?
    public var isDownsampled: Bool { image.width < width || image.height < height }

    public static func supportsFilename(_ name: String) -> Bool { type(for: name) != nil }

    private static func type(for name: String) -> UTType? {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": .png
        case "jpg", "jpeg": .jpeg
        case "gif": .gif
        case "tif", "tiff": .tiff
        case "bmp": .bmp
        case "webp": .webP
        case "avif": UTType("public.avif")
        case "ico": .ico
        case "icns": .icns
        case "psd": UTType("com.adobe.photoshop-image")
        case "heic": .heic
        case "heif": .heif
        case "pdf": .pdf
        default: nil
        }
    }

    package static func decode(_ bytes: Data, filename: String, maximumSide: Int = maximumPreviewSide,
                                pdfPage: Int = 1, check: () throws -> Void) throws -> Self {
        try check()
        guard (1...maximumPreviewSide).contains(maximumSide),
              bytes.count <= maximumSourceBytes, let expected = type(for: filename) else {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        if expected == .pdf { return try renderPDF(bytes, pageNumber: pdfPage, maximumSide: maximumSide, check: check) }
        guard pdfPage == 1,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let observed = CGImageSourceGetType(source).map({ $0 as String }),
              observed == expected.identifier || expected == .heif && observed == UTType.heic.identifier else {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        let frames = CGImageSourceGetCount(source)
        guard frames > 0 else { throw ArchiveImagePreviewFailure.invalidImage }
        let icon = expected == .ico || expected == .icns
        let representation: Representation
        if icon {
            guard frames <= 64 else { throw ArchiveImagePreviewFailure.dimensionsTooLarge }
            var best: Representation?
            for index in 0..<frames {
                try check()
                guard let candidate = try? Self.representation(at: index, in: source) else { continue }
                // Prefer the smallest representation that fills the requested
                // preview, or the largest available one below that size.
                let side = candidate.side
                if let current = best {
                    let preferred = current.side >= maximumSide ? maximumSide..<current.side : (current.side + 1)..<Int.max
                    guard preferred.contains(side) else { continue }
                }
                best = candidate
            }
            guard let best else { throw ArchiveImagePreviewFailure.invalidImage }
            representation = best
        } else {
            representation = try Self.representation(at: 0, in: source)
        }
        try check()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let index = representation.index
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
              thumbnail.width <= maximumSide, thumbnail.height <= maximumSide else {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        try check()
        return .init(image: thumbnail, width: representation.width, height: representation.height,
                     showsFirstFrame: !icon && frames > 1, pdfPageCount: nil)
    }

    private static func renderPDF(_ bytes: Data, pageNumber: Int, maximumSide: Int, check: () throws -> Void) throws -> Self {
        guard let provider = CGDataProvider(data: bytes as CFData), let document = CGPDFDocument(provider),
              !document.isEncrypted || document.isUnlocked else {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        let pages = document.numberOfPages
        guard pageNumber > 0, pageNumber <= pages, let page = document.page(at: pageNumber) else {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        let bounds = page.getBoxRect(.cropBox)
        let rotates = page.rotationAngle % 180 != 0
        let dimensions = rotates ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        guard pages > 0, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { throw ArchiveImagePreviewFailure.invalidImage }
        let factor = CGFloat(maximumSide) / max(dimensions.width, dimensions.height)
        guard factor.isFinite else { throw ArchiveImagePreviewFailure.dimensionsTooLarge }
        let width = Int(max(1, min(CGFloat(maximumSide), (dimensions.width * factor).rounded())))
        let height = Int(max(1, min(CGFloat(maximumSide), (dimensions.height * factor).rounded())))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ArchiveImagePreviewFailure.dimensionsTooLarge
        }
        try check()
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(target)
        // Core Graphics fits the page without enlarging it. When rendering at
        // higher pixel density, fit in points first and scale the canvas.
        let density = max(1, factor)
        let paper = CGRect(x: 0, y: 0, width: target.width / density, height: target.height / density)
        context.scaleBy(x: density, y: density)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        try check()
        guard let image = context.makeImage() else { throw ArchiveImagePreviewFailure.invalidImage }
        return .init(image: image, width: width, height: height, showsFirstFrame: false, pdfPageCount: pages)
    }

    private struct Representation {
        let index, width, height: Int
        var side: Int { max(width, height) }
    }

    private static func representation(at index: Int, in source: CGImageSource) throws -> Representation {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw ArchiveImagePreviewFailure.invalidImage }
        guard width <= 16_384, height <= 16_384, width <= maximumImagePixels / height else {
            throw ArchiveImagePreviewFailure.dimensionsTooLarge
        }
        let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        return .init(index: index, width: rotated ? height : width, height: rotated ? width : height)
    }
}

/// A verified, bounded snapshot can render another page after its provider
/// request and source access have finished. No URL or bytes are exposed.
@_spi(ApplicationOwnership)
public struct RasterPDFSnapshot: Sendable {
    public let pageCount: Int
    private let bytes: Data

    package init?(bytes: Data, preview: ArchiveImagePreview) {
        guard let pageCount = preview.pdfPageCount, pageCount > 1, bytes.count <= ArchiveImagePreview.maximumSourceBytes else { return nil }
        self.bytes = bytes
        self.pageCount = pageCount
    }

    public func renderPage(_ number: Int) async throws -> ArchiveImagePreview {
        guard (1...pageCount).contains(number) else { throw ArchiveImagePreviewFailure.invalidImage }
        try Task.checkCancellation()
        let draw = Task.detached(priority: .userInitiated) { [bytes] in
            try ArchiveImagePreview.decode(bytes, filename: "PDF.pdf", pdfPage: number, check: Task.checkCancellation)
        }
        return try await withTaskCancellationHandler {
            let preview = try await draw.value
            try Task.checkCancellation()
            return preview
        } onCancel: { draw.cancel() }
    }
}
