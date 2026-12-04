import AppKit
@_spi(ApplicationOwnership) import ArchiveStorage
@_spi(ApplicationOwnership) import LocalStorage

/// One read-only native raster window per connected browser tab.
@MainActor final class CloudRasterPresentation {
    private var preview: NativeRasterSnapshotWindow?

    static func canPresent(in window: NSWindow, from browser: BrowserViewController) -> Bool {
        browser.viewIfLoaded?.window === window && browser.isActiveCommandPane && !browser.isBrowserSuspended
            && window.attachedSheet == nil && (browser.isControlledVerification || window.isKeyWindow && window.isVisible)
    }

    func present(_ snapshot: CloudRasterSnapshot, named name: String, provider: String, thumbnail: Bool = false,
                 in window: NSWindow, from browser: BrowserViewController) {
        guard Self.canPresent(in: window, from: browser) else { return }
        let owner = preview ?? NativeRasterSnapshotWindow(settings: browser.settings, relativeTo: window)
        preview = owner
        owner.onClose = { [weak self, weak owner] in
            if self?.preview === owner { self?.preview = nil }
        }
        let dimensions = snapshot.raster.pdfPageCount == nil
            ? "\(snapshot.raster.width.formatted()) × \(snapshot.raster.height.formatted())" : nil
        let details = [thumbnail ? "Provider thumbnail" : "Read-only snapshot", provider, dimensions,
            snapshot.raster.showsFirstFrame ? "First frame" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        owner.present(snapshot.raster.image, title: name, caption: details, pdf: snapshot.pdf,
            visible: !browser.isControlledVerification)
    }

    func takeWindow() -> NativeRasterSnapshotWindow? {
        let owner = preview
        preview = nil
        return owner
    }

    static func failureMessage(_ error: Error) -> String? {
        guard let failure = error as? ArchiveImagePreviewFailure else { return nil }
        switch failure {
        case .invalidImage: return "This image or PDF couldn’t be displayed."
        case .dimensionsTooLarge: return "This image is too large to preview."
        }
    }

    #if DEBUG
    var verifiedWindow: NSWindow? { preview?.verifiedRasterWindow }
    #endif
}
