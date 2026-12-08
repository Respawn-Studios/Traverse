import AppKit
@_spi(ApplicationOwnership) import ExplorerCore

/// Provider identity stays visible in folder tabs and on connection shortcuts.
/// Brand assets retain their native colors and proportions. App symbols
/// distinguish services wherever compact brand artwork is unavailable.
@MainActor struct BrowserProviderMark {
    private enum Artwork: String, CaseIterable {
        case googleDrive = "GoogleDriveMark"
        case dropbox = "DropboxMark"
        case koofr = "KoofrMark"
        case ownCloud = "OwnCloudCompatibilityMark"
        case synology = "SynologyCompatibilityMark"
    }

    let name: String
    let symbolName: String
    private let artwork: Artwork?
    private let accent: NSColor?

    private init(_ name: String, symbol: String, artwork: Artwork? = nil, accent: NSColor? = nil) {
        self.name = name
        symbolName = symbol
        self.artwork = artwork
        self.accent = accent
    }

    static let googleDrive = Self("Google Drive", symbol: "triangle", artwork: .googleDrive)
    static let dropbox = Self("Dropbox", symbol: "tray.full", artwork: .dropbox)
    static let oneDrive = Self("OneDrive", symbol: "cloud.fill", accent: .systemBlue)
    static let seafile = Self("Seafile", symbol: "book.closed.fill", accent: .systemOrange)
    static let s3Storage = objectStorage(.compatible)

    static func objectStorage(_ service: ExplorerCore.S3ObjectStorageService) -> Self {
        let (icon, accent): (String, NSColor) = switch service {
        case .compatible: ("shippingbox", .secondaryLabelColor)
        case .amazon: ("shippingbox.fill", .systemOrange)
        case .cloudflare: ("cloud.sun.fill", .systemOrange)
        case .backblaze: ("cylinder.split.1x2.fill", .systemRed)
        case .wasabi: ("tray.2.fill", .systemGreen)
        case .digitalOcean: ("water.waves", .systemBlue)
        case .hetzner: ("externaldrive.fill.badge.checkmark", .systemRed)
        case .scaleway: ("square.stack.3d.up.fill", .systemPurple)
        }
        return Self(service.name, symbol: icon, accent: accent)
    }

    static func synced(_ drive: MacSyncedCloudDrive) -> Self {
        switch drive {
        case .googleDrive, .googleDriveMirror: Self(drive.name, symbol: drive.icon, artwork: .googleDrive)
        case .dropboxDrive: Self(drive.name, symbol: drive.icon, artwork: .dropbox)
        case .oneDrive: .oneDrive
        case .iCloud: Self(drive.name, symbol: "icloud.fill", accent: .systemCyan)
        case .boxDrive: Self(drive.name, symbol: "archivebox.fill", accent: .systemIndigo)
        }
    }

    static func webDAV(_ provider: WebDAVProvider) -> Self {
        let (icon, accent): (String, NSColor) = switch provider {
        case .standard: ("network", .secondaryLabelColor)
        case .nextcloud: ("point.3.connected.trianglepath.dotted", .systemCyan)
        case .ownCloudServer: ("externaldrive.connected.to.line.below", .systemBlue)
        case .ownCloudInfiniteScale: ("square.stack.3d.up", .systemIndigo)
        case .openCloud: ("cloud.circle", .systemPurple)
        case .pydioCells: ("square.grid.2x2.fill", .systemOrange)
        case .koofr: ("archivebox", .systemGreen)
        case .hetznerStorageBox: ("externaldrive.fill", .systemRed)
        case .synology: ("server.rack", .systemGray)
        case .pCloud: ("lock.shield.fill", .systemTeal)
        case .kDrive: ("tray.full.fill", .systemBlue)
        case .fastmail: ("folder.badge.person.crop", .systemPurple)
        }
        return Self(provider.name, symbol: icon, artwork: provider == .koofr ? .koofr : nil, accent: accent)
    }

    static func forLocation(_ location: BrowserLocation) -> Self? {
        switch location {
        case .googleDrive: .googleDrive
        case .dropbox: .dropbox
        case .oneDrive: .oneDrive
        case .webDAV(let folder): .webDAV(folder.provider)
        case .seafile: .seafile
        case .s3Bucket(let folder): .objectStorage(folder.service)
        case .kDriveAPI: .webDAV(.kDrive)
        case .pCloudAPI: .webDAV(.pCloud)
        case .koofrAPI: .webDAV(.koofr)
        default: nil
        }
    }

    static func compatibilityHeader(for provider: WebDAVProvider) -> NSView? {
        let (artwork, background, size, heading): (Artwork, NSColor, CGFloat, String)
        switch provider {
        case .ownCloudServer, .ownCloudInfiniteScale:
            (artwork, background, size, heading) = (.ownCloud, NSColor(srgbRed: 4 / 255, green: 30 / 255, blue: 66 / 255, alpha: 1),
                                                    86, "Works with ownCloud")
        case .synology:
            (artwork, background, size, heading) = (.synology, .white, 100, "Compatible with Synology NAS")
        default: return nil
        }
        guard let original = approvedImages[artwork] else { return nil }
        let mark = NSImageView(image: original)
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.imageScaling = .scaleProportionallyUpOrDown
        mark.setAccessibilityLabel(provider == .synology ? "Synology logo" : "ownCloud logo")
        mark.wantsLayer = true
        mark.layer?.backgroundColor = background.cgColor
        mark.layer?.cornerRadius = 7
        mark.widthAnchor.constraint(equalToConstant: size).isActive = true
        mark.heightAnchor.constraint(equalToConstant: size).isActive = true
        let compatible = label(heading, size: 13, weight: .semibold)
        guard provider == .synology else { return stack([mark, compatible], orientation: .horizontal, spacing: 18) }
        let credit = NSTextField(wrappingLabelWithString: "The “Synology” logo are trademarks of Synology, Inc., registered in the Republic of China (Taiwan) and other regions.")
        credit.textColor = .secondaryLabelColor
        InterfaceMetrics.setFont(credit, base: .systemFont(ofSize: 10))
        credit.preferredMaxLayoutWidth = 220
        return stack([mark, stack([compatible, credit], orientation: .vertical, spacing: 4)], orientation: .horizontal, spacing: 24)
    }

    private static let approvedImages: [Artwork: NSImage] = {
        Dictionary(uniqueKeysWithValues: Artwork.allCases.compactMap { artwork in
            guard let url = Bundle.main.url(forResource: artwork.rawValue, withExtension: "png"),
                  let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return nil }
            image.isTemplate = false
            return (artwork, image)
        })
    }()

    func image(maximumSize: CGFloat) -> NSImage? {
        let canvas = NSSize(width: maximumSize, height: maximumSize)
        if let artwork, let original = Self.approvedImages[artwork], let image = original.copy() as? NSImage {
            if artwork == .koofr {
                // The brand guide permits this full-color glyph on white.
                // Draw that background separately and leave the original PNG intact.
                return NSImage(size: canvas, flipped: false) { bounds in
                    let corner = bounds.width * 0.16
                    NSColor.white.setFill()
                    NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner).fill()
                    let inset = bounds.width * 0.12
                    image.draw(in: bounds.insetBy(dx: inset, dy: inset), from: .zero, operation: .sourceOver, fraction: 1)
                    return true
                }
            }
            let srcWidth = max(1, original.size.width)
            let srcHeight = max(1, original.size.height)
            let scale = min(maximumSize / srcWidth, maximumSize / srcHeight)
            let drawSize = NSSize(width: srcWidth * scale, height: srcHeight * scale)
            let framed = NSImage(size: canvas, flipped: false) { bounds in
                let target = NSRect(
                    x: (bounds.width - drawSize.width) / 2,
                    y: (bounds.height - drawSize.height) / 2,
                    width: drawSize.width,
                    height: drawSize.height
                )
                image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
            framed.isTemplate = false
            return framed
        }
        guard let image = symbol(symbolName, name) ?? symbol("cloud", name) else { return nil }
        guard let accent else { return image }
        let size = NSImage.SymbolConfiguration(pointSize: maximumSize * 0.82, weight: .semibold)
        let colors = NSImage.SymbolConfiguration(paletteColors: [accent])
        guard let colored = image.withSymbolConfiguration(size.applying(colors)) else { return image }
        colored.isTemplate = false
        let srcWidth = max(1, colored.size.width)
        let srcHeight = max(1, colored.size.height)
        let scale = min(maximumSize / srcWidth, maximumSize / srcHeight)
        let drawSize = NSSize(width: srcWidth * scale, height: srcHeight * scale)
        let framed = NSImage(size: canvas, flipped: false) { bounds in
            let target = NSRect(
                x: (bounds.width - drawSize.width) / 2,
                y: (bounds.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            colored.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        framed.isTemplate = false
        return framed
    }
}
