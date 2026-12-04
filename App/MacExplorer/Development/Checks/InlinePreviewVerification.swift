#if DEBUG
import AppKit
import ArchiveStorage
import CoreGraphics
import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import ImageIO
import LocalStorage

@MainActor
enum InlinePreviewVerification {
    nonisolated static func generatedRow(at url: URL, onlineOnly: Bool = false, matching row: FileEntry? = nil) throws -> FileEntry {
        var observed = stat()
        guard lstat(url.path, &observed) == 0, observed.st_mode & S_IFMT == S_IFREG,
              row?.matchesObservedFile(observed) != false else {
            throw UIVerification.Failure(message: "Could not observe the generated preview fixture")
        }
        var result = FileEntry(url: url, name: row?.name ?? url.lastPathComponent, kind: .file,
            byteCount: row?.byteCount, modifiedAt: row?.modifiedAt, createdAt: row?.createdAt,
            accessedAt: row?.accessedAt, isDataless: onlineOnly)
        result.recordListedFileIdentity(observed)
        return result
    }

    /// System document renderers and extended body checks have their own opt-in.
    static func run(in testRoot: URL, renderKnownFixtures: Bool = false, evidence: URL? = nil) async throws -> [String] {
        guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"],
              testRoot.standardizedFileURL == URL(fileURLWithPath: declared, isDirectory: true).standardizedFileURL,
              testRoot.standardizedFileURL == testRoot.resolvingSymlinksInPath().standardizedFileURL else {
            throw UIVerification.Failure(message: "Inline preview verification requires its explicit unredirected fixture root.")
        }
        let owned = testRoot.appendingPathComponent("inline-preview-\(UUID().uuidString)", isDirectory: true)
        let text = owned.appendingPathComponent("ordinary.txt")
        let unknown = owned.appendingPathComponent("unsupported.generated")
        let source = owned.appendingPathComponent("Settings.json")
        let onlineURL = owned.appendingPathComponent("online-only.txt")
        let html = owned.appendingPathComponent("Network content.html")
        let plist = owned.appendingPathComponent("Generated Binary.plist")
        let wasm = owned.appendingPathComponent("Generated Module.wasm")
        let compressedFixtures = [
            (owned.appendingPathComponent("Generated Log.txt.gz"), "Generated gzip text 🧭\n",
             "H4sIAAAAAAAC/3NPzUstSixJTVFIr8osUChJrShR+DB/+VouAAXsU4UZAAAA"),
            (owned.appendingPathComponent("Generated Log.txt.bz2"), "Generated bzip2 text 🧭\n",
             "QlpoOTFBWSZTWagh80gAAALdsIAQQAAQAACANiFUUAAAgIJAACAAIoMmgxqZCmTEyDIyEJlNk6e2uCewfWBMSfxdyRThQkKgh80g"),
            (owned.appendingPathComponent("Generated Log.txt.xz"), "Generated XZ text 🧭\n",
             "/Td6WFoAAAFpIt42AgAhAQwAAACPmEGcAQAWR2VuZXJhdGVkIFhaIHRleHQg8J+nrQoAAPId7+kAASsXhc0l1ZBCmQ0BAAAAAAFZWg=="),
            (owned.appendingPathComponent("Generated Log.txt.br"), "Generated Brotli text 🧭\n",
             "Cw2AR2VuZXJhdGVkIEJyb3RsaSB0ZXh0IPCfp60KAw==")
        ]
        let sourceText = "{\n  \"project\": \"Compass 🧭\",\n  \"enabled\": true\n}\n"
        let htmlSource = "<html><img src='https://invalid.example/should-not-load'></html>"
        let package = owned.appendingPathComponent("Package.app", isDirectory: true)
        let symbolic = owned.appendingPathComponent("symbolic.txt")
        let alias = owned.appendingPathComponent("alias.txt")
        let fifo = owned.appendingPathComponent("special.txt")
        let missing = owned.appendingPathComponent("missing.txt")
        let (ordinary, unknownRow, onlineOnly, compressedRows, wasmRow) = try await Task.detached {
            let manager = FileManager()
            try manager.createDirectory(at: owned, withIntermediateDirectories: false)
            try Data("mac-explorer-inline-preview-fixture-v1".utf8).write(to: owned.appendingPathComponent(".fixture-owner"), options: .withoutOverwriting)
            try Data("Generated inline preview fixture\nNo personal file body is used.\n".utf8).write(to: text, options: .withoutOverwriting)
            try Data(htmlSource.utf8).write(to: unknown, options: .withoutOverwriting)
            let compressedRows = try compressedFixtures.map { url, _, base64 in
                guard let packed = Data(base64Encoded: base64) else {
                    throw UIVerification.Failure(message: "Could not prepare the generated compressed text")
                }
                try packed.write(to: url, options: .withoutOverwriting)
                return try generatedRow(at: url)
            }
            let module = Data([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
                1, 4, 1, 0x60, 0, 0, 3, 2, 1, 0, 7, 7, 1, 3, 0x72, 0x75, 0x6e, 0, 0, 10, 4, 1, 2, 0, 0x0b])
            try module.write(to: wasm, options: .withoutOverwriting)
            if renderKnownFixtures {
                try Data(sourceText.utf8).write(to: source, options: .withoutOverwriting)
                try Data(htmlSource.utf8).write(to: html, options: .withoutOverwriting)
                try PropertyListSerialization.data(fromPropertyList: ["Enabled": true, "Name": "Compass 🧭"], format: .binary, options: 0)
                    .write(to: plist, options: .withoutOverwriting)
            }
            try manager.createDirectory(at: package, withIntermediateDirectories: false)
            try manager.createSymbolicLink(at: symbolic, withDestinationURL: text)
            let bookmark = try text.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            try URL.writeBookmarkData(bookmark, to: alias)
            let result = fifo.withUnsafeFileSystemRepresentation { $0.map { mkfifo($0, 0o600) } ?? -1 }
            guard result == 0 else { throw UIVerification.Failure(message: "Could not create owned special-file preview fixture") }
            try Data().write(to: onlineURL, options: .withoutOverwriting)
            let onlineOnly = try generatedRow(at: onlineURL, onlineOnly: true)
            try manager.moveItem(at: onlineURL, to: owned.appendingPathComponent("retained-placeholder"))
            return (try generatedRow(at: text), try generatedRow(at: unknown), onlineOnly, compressedRows,
                    try generatedRow(at: wasm))
        }.value
        let reader = LocalFileSystem(activityGate: ApplicationFileActivity.gate)
        let heldCompressedTARs = CompressedTARFeature.xzAvailable ? ["Held.tar.zst"] : ["Held.tar.xz", "Held.tar.zst"]
        let otherArchives = (heldCompressedTARs + ["Online.zip"]).map { name in
            FileEntry(url: owned.appendingPathComponent(name), name: name, kind: .file, isDataless: name == "Online.zip")
        }
        guard case .nativeQuickLook = try await reader.prepareInlinePreview(ordinary) else {
            throw UIVerification.Failure(message: "Generated ordinary text was not eligible")
        }
        let metadataOnly = [
            unknownRow,
            FileEntry(url: package, name: package.lastPathComponent, kind: .package),
            FileEntry(url: symbolic, name: symbolic.lastPathComponent, kind: .symbolicLink),
            FileEntry(url: alias, name: alias.lastPathComponent, kind: .file),
            FileEntry(url: fifo, name: fifo.lastPathComponent, kind: .file),
            FileEntry(url: missing, name: missing.lastPathComponent, kind: .file)
        ]
        for entry in metadataOnly {
            guard case .metadataOnly = try await reader.prepareInlinePreview(entry) else {
                throw UIVerification.Failure(message: "Unsafe/generated fallback item was admitted to inline renderer")
            }
        }
        guard case .onlineOnly = try await reader.prepareInlinePreview(onlineOnly) else {
            throw UIVerification.Failure(message: "Expected an online-only status without renderer preparation")
        }
        var checks = ["Inline metadata eligibility admits generated plain text and refuses a real Finder alias, symlink, package, FIFO, missing item and unknown type without body rendering"]

        let settings = BrowserSettings(persist: false)
        settings.autoRefreshFolders = false
        let browser = BrowserViewController(settings: settings)
        browser.pinsController = BrowserPinsController(stateDirectory: nil)
        _ = browser.view
        browser.tabs[browser.activeIndex].navigate(to: .directory(owned))
        let onlineAppearance = browser.fileOpeningAppearance(onlineOnly)
        try require(onlineAppearance.badge == .onlineOnly && onlineAppearance.explanation?.contains("Online only") == true,
                    "Generated online-only metadata lost its cloud status")
        browser.restoringScroll = false
        browser.isLoading = false
        browser.displayedEntries = [ordinary, onlineOnly, wasmRow] + compressedRows + metadataOnly + otherArchives
        browser.rawEntries = browser.displayedEntries
        browser.rowsByURL = Dictionary(uniqueKeysWithValues: browser.displayedEntries.enumerated().map { ($0.element.url, $0.offset) })
        try require(browser.isVerificationSession, "Generated default Open must use the captured boundary")
        var defaultOpens: [URL] = []
        browser.defaultOpenForVerification = { url in defaultOpens.append(url); return true }
        settings.opensArchivesInTraverse = true
        for archive in otherArchives {
            browser.renderFilePresentation(selection: [archive.url])
            try require(browser.selectedArchiveURL == nil && browser.fileOpeningAppearance(archive).cue != .archive,
                        "Unsupported or online-only archive advertised native browsing")
            browser.openSelection(nil)
        }
        browser.defaultOpenForVerification = nil
        try require(defaultOpens == otherArchives.map(\.url) && browser.location == .directory(owned)
                    && browser.currentArchive == nil, "Ordinary Open did not keep an unsupported archive with the default app")
        try require(FileOpeningAppearance.archiveKind(name: "Public.tar.xz", zipAvailable: true, tarAvailable: true) == nil,
                    "XZ escaped its development-only gate")
        checks.append("Unqualified and online-only archives keep the default app route; XZ is available only through its explicit development gate.")
        let controller = BrowserInlinePreviewController()
        func select(_ url: URL) { browser.renderFilePresentation(selection: [url]); controller.updateSelection(from: browser) }
        select(text)
        try require(!controller.isEnabled && controller.state == .disabled && controller.hasReleasedSession,
                    "Ordinary browsing enabled or retained an inline renderer")
        controller.setEnabled(true)
        select(text)
        controller.setEnabled(false)
        try await Task.sleep(for: .milliseconds(250))
        try require(controller.state == .disabled && controller.hasReleasedSession && controller.renderedURL == nil,
                    "Disable allowed late preview preparation to retain/render selected data")
        controller.setEnabled(true)
        select(onlineURL)
        try await waitUntil("Online status offers an explicit Finder action") {
            controller.state == .metadataOnly && actionButton("preview-reveal-online-item", in: controller)?.isHidden == false
        }
        guard let reveal = actionButton("preview-reveal-online-item", in: controller) else {
            throw UIVerification.Failure(message: "Missing native Finder action for the online-only selection")
        }
        try require(reveal.title == "Reveal in Finder" && controller.renderedURL == nil,
                    "The online-only action retained a renderer")
        select(text)
        try require(reveal.isHidden, "Changing selection left the old Finder action visible")
        select(unknown)
        try await waitUntil("Latest metadata fallback") { controller.state == .metadataOnly }
        try require(controller.renderedURL == nil && reveal.isHidden, "A stale renderer or Finder action survived selection change")
        checks.append("Online-only Preview shows an explicit Finder action for the selected row, without preparing body content or opening Finder during verification")
        let unobserved = FileEntry(url: text, name: text.lastPathComponent, kind: .file)
        guard let ordinaryRow = browser.rowsByURL[text] else {
            throw UIVerification.Failure(message: "The generated ordinary Preview row disappeared")
        }
        browser.displayedEntries[ordinaryRow] = unobserved
        select(text)
        try require(controller.state == .metadataOnly && controller.renderedURL == nil && !controller.canEditSource(from: browser),
                    "A regular row missing its native observation entered Preview preparation")
        browser.displayedEntries[ordinaryRow] = ordinary
        checks.append("Browser Preview requires a native observation before preparing a regular file.")
        for (url, expected, _) in compressedFixtures {
            select(url)
            try await waitUntil("Standalone compressed text in read-only Preview") { controller.state == .previewing }
            let views = UIVerification.viewTree(from: controller.view)
            let preview = views.compactMap { $0 as? TextPreviewView }.first?.textView
            try require(preview?.string == expected && preview?.isEditable == false
                && controller.renderedURL == nil && !views.compactMap { $0 as? NSButton }.contains {
                    !$0.isHidden && ["Edit in Traverse", "Edit a Local Copy"].contains($0.title)
                }, "Standalone compressed text should use exact checked bytes and give no editor action")
        }
        checks.append("Standalone gzip, bzip2, XZ and Brotli files render checked UTF-8 in the local read-only Preview pane.")
        select(wasm)
        try await waitUntil("WebAssembly layout in read-only Preview") { controller.state == .previewing }
        let moduleView = UIVerification.viewTree(from: controller.view).compactMap { $0 as? TextPreviewView }.first?.textView
        try require(moduleView?.string.contains("WebAssembly core module · version 1") == true
            && moduleView?.string.contains("\"run\"  •  function index 0") == true
            && moduleView?.string.contains("Code  •  4 bytes") == true
            && moduleView?.isEditable == false && controller.renderedURL == nil
            && !controller.canEditSource(from: browser), "Generated WebAssembly should show a read-only layout and exports")
        checks.append("Local WebAssembly Preview displays section layout and bounded exports in a selectable read-only view.")
        select(text)
        browser.sessionID = UUID()
        controller.endSession()
        try await Task.sleep(for: .milliseconds(250))
        try require(controller.hasReleasedSession && controller.renderedURL == nil, "Visit change retained stale preview resources")
        checks.append("Inline preview starts off; explicit enablement, selection churn, Disable and visit invalidation reject stale renderer work and release sessions")

        let held = HeldInlinePreviewReader()
        let retry = BrowserInlinePreviewController(reader: held)
        let retryWindow = NSWindow(contentRect: .init(x: 0, y: 0, width: 1_040, height: 620),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        retryWindow.isReleasedWhenClosed = false
        retryWindow.isRestorable = false
        let retryContents = NSStackView(views: [browser.view, retry.view])
        retryContents.orientation = .horizontal
        retryContents.distribution = .fillEqually
        retryWindow.contentView = retryContents
        defer { retryWindow.close() }
        guard let activity = UIVerification.viewTree(from: retry.view).first(where: {
            $0.accessibilityIdentifier() == "inline-preview-status"
        }) as? NSTextField else { throw UIVerification.Failure(message: "Missing native Preview status") }
        retry.setEnabled(true)
        browser.renderFilePresentation(selection: [text]); retry.updateSelection(from: browser)
        try require(retry.state == .preparing && activity.stringValue.trimmingCharacters(in: .whitespaces).isEmpty,
                    "A brief Preview request immediately showed a preparing caption")
        try await waitUntil("The longer read shows its current activity caption") {
            retry.state == .preparing && activity.stringValue == "Preparing preview…"
        }
        await held.release(failing: true)
        try await waitUntil("Current failed preview offers Retry") {
            retry.state == .metadataOnly && actionButton("preview-retry", in: retry)?.isHidden == false
        }
        guard let retryButton = actionButton("preview-retry", in: retry) else {
            throw UIVerification.Failure(message: "Missing Retry Preview action")
        }
        let retryText = try TextDocumentValue.original(Data("Generated retry result\n".utf8))
        await held.release(returning: .sourceText(retryText))
        try require(retryWindow.makeFirstResponder(retryButton) && retryWindow.firstResponder === retryButton,
                    "The generated Retry button did not accept native keyboard focus")
        retryButton.performClick(nil)
        try require(retry.state == .preparing && retryButton.isHidden && browser.selectedURLs == [text],
                    "Retry did not retain the selected row")
        try require(activity.stringValue.trimmingCharacters(in: .whitespaces).isEmpty,
                    "Retry retained the earlier visit's activity caption")
        try await waitUntil("Retried preview returns without replacing the pane") { retry.state == .previewing }
        let retried = await held.snapshot()
        try require(retried.started == 2 && retried.maximum == 1 && retried.active == 0 && retryButton.isHidden,
                    "Retry did not use exactly one new read alongside the original owner")
        try require(retryWindow.firstResponder === retry.keyboardFocusTarget && retryWindow.firstResponder is NSTextView,
                    "Retry lost keyboard focus before the current Preview text could receive it")
        await held.release(failing: true)
        browser.renderFilePresentation(selection: [unknown]); retry.updateSelection(from: browser)
        try await waitUntil("Another preview can offer its own retry") { retry.state == .metadataOnly && !retryButton.isHidden }
        try require(retryWindow.makeFirstResponder(retryButton), "The second Retry button did not accept focus")
        retryButton.performClick(nil)
        try require(retry.state == .preparing && retryWindow.firstResponder === retry.keyboardFocusTarget,
                    "Preview did not hold focus during the second attempt")
        browser.focusBrowserContent()
        try await waitUntil("The second preview refuses while focus is in the file list") {
            retry.state == .metadataOnly && !retryButton.isHidden
        }
        try require(retryWindow.firstResponder === browser.activeFileView && browser.selectedURLs == [unknown],
                    "The current Preview took back focus after the user returned to the file list")
        browser.renderFilePresentation(selection: [onlineURL])
        retryButton.performClick(nil)
        retry.setEnabled(false)
        try await waitUntil("Superseded preview owner drained") { retry.hasReleasedSession }
        let stopped = await held.snapshot()
        try require(stopped.started == 4 && browser.selectedURLs == [onlineURL], "Retry used a superseded selection")
        checks.append("Retry Preview keeps keyboard focus through a current read, honors a user's focus move, and rejects a superseded selection")
        checks.append("The native Preview caption stays quiet during a brief read, reports a held read and clears on retry or supersession.")

        if renderKnownFixtures {
            let thumbnailFolder = owned.appendingPathComponent("Thumbnails", isDirectory: true)
            let png = thumbnailFolder.appendingPathComponent("generated.png")
            let pdf = thumbnailFolder.appendingPathComponent("generated.pdf")
            let bmp = thumbnailFolder.appendingPathComponent("generated.bmp")
            let webp = thumbnailFolder.appendingPathComponent("generated.webp")
            let ico = thumbnailFolder.appendingPathComponent("generated.ico")
            let icns = thumbnailFolder.appendingPathComponent("generated.icns")
            let psd = thumbnailFolder.appendingPathComponent("generated.psd")
            let avif = thumbnailFolder.appendingPathComponent("generated.avif")
            let avifWriterAvailable = (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true
            let inlineRasters = [ico, icns, psd] + (avifWriterAvailable ? [avif] : [])
            let mislabeled = owned.appendingPathComponent("mislabeled.ico")
            let mislabeledPSD = owned.appendingPathComponent("mislabeled.psd")
            let document = owned.appendingPathComponent("Generated document.odt")
            let providerFolder = owned.appendingPathComponent("CloudStorage", isDirectory: true)
            let providerDocument = providerFolder.appendingPathComponent(document.lastPathComponent)
            let providerPDF = providerFolder.appendingPathComponent("Resident PDF.pdf")
            let wrongDocumentType = owned.appendingPathComponent("Mislabeled document.ods")
            let iconImages = [png, pdf, bmp, webp] + inlineRasters
            try await Task.detached {
                try FileManager.default.createDirectory(at: thumbnailFolder, withIntermediateDirectories: false)
                // A generated ODT with a stored media type and one 96 × 64 PNG.
                guard let openDocument = Data(base64Encoded: """
                UEsDBBQAAAAAAAAAIQBexjIMJwAAACcAAAAIAAAAbWltZXR5cGVhcHBsaWNhdGlvbi92bmQub2FzaXMub3BlbmRv
                Y3VtZW50LnRleHRQSwMEFAAAAAAAAAAhAECzyVMKAAAACgAAAAsAAABjb250ZW50LnhtbDxmaXh0dXJlLz5QSwME
                FAAAAAAAAAAhAECzyVMKAAAACgAAABUAAABNRVRBLUlORi9tYW5pZmVzdC54bWw8Zml4dHVyZS8+UEsDBBQAAAAA
                AAAAIQCHGVTq1QAAANUAAAAYAAAAVGh1bWJuYWlscy90aHVtYm5haWwucG5niVBORw0KGgoAAAANSUhEUgAAAGAA
                AABACAIAAABqVuVZAAAAnElEQVR4nO3bwQmAMBBE0XTj3Q7Shm1YtwSswA68hUyWB78AeWSZk+04u35qy78gPECA
                AAECFBygmUDPeLcIECBAgAAFBwgQIECAggOUCtSve1V7AC1/GoAAAUoIUCqQFQPkxAABAgSoLJAVA+TEAAECBKgs
                kBUD5MQAAQIEqCyQFQPkxAABAgSoLJAVA+SHOkCAAAFKDhAgQFP7AIBFfr/4OAcpAAAAAElFTkSuQmCCUEsBAhQD
                FAAAAAAAAAAhAF7GMgwnAAAAJwAAAAgAAAAAAAAAAAAAAKSBAAAAAG1pbWV0eXBlUEsBAhQDFAAAAAAAAAAhAECz
                yVMKAAAACgAAAAsAAAAAAAAAAAAAAKSBTQAAAGNvbnRlbnQueG1sUEsBAhQDFAAAAAAAAAAhAECzyVMKAAAACgAA
                ABUAAAAAAAAAAAAAAKSBgAAAAE1FVEEtSU5GL21hbmlmZXN0LnhtbFBLAQIUAxQAAAAAAAAAIQCHGVTq1QAAANUA
                AAAYAAAAAAAAAAAAAACkgb0AAABUaHVtYm5haWxzL3RodW1ibmFpbC5wbmdQSwUGAAAAAAQABAD4AAAAyAEAAAAA
                """, options: .ignoreUnknownCharacters) else {
                    throw UIVerification.Failure(message: "Could not create the generated document preview fixture")
                }
                try openDocument.write(to: document, options: .withoutOverwriting)
                try FileManager.default.createDirectory(at: providerFolder, withIntermediateDirectories: false)
                try openDocument.write(to: providerDocument, options: .withoutOverwriting)
                try openDocument.write(to: wrongDocumentType, options: .withoutOverwriting)
                guard let bitmap = CGContext(data: nil, width: 480, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let destination = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) else {
                    throw UIVerification.Failure(message: "Could not create generated PNG preview fixture")
                }
                bitmap.setFillColor(CGColor(red: 0.08, green: 0.15, blue: 0.32, alpha: 1))
                bitmap.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
                bitmap.setFillColor(CGColor(red: 0.2, green: 0.65, blue: 0.9, alpha: 1))
                bitmap.fill(CGRect(x: 30, y: 30, width: 195, height: 260))
                bitmap.setFillColor(CGColor(red: 0.95, green: 0.65, blue: 0.3, alpha: 1))
                bitmap.fill(CGRect(x: 255, y: 30, width: 195, height: 260))
                guard let image = bitmap.makeImage() else { throw UIVerification.Failure(message: "Generated PNG drawing failed") }
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else { throw UIVerification.Failure(message: "Generated PNG encoding failed") }
                guard let bitmapDestination = CGImageDestinationCreateWithURL(bmp as CFURL, "com.microsoft.bmp" as CFString, 1, nil),
                      let webImage = Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvD8ABAAfQyT51uf+BiOh/AAA=") else {
                    throw UIVerification.Failure(message: "Could not prepare the generated BMP or WebP fixture")
                }
                CGImageDestinationAddImage(bitmapDestination, image, nil)
                guard CGImageDestinationFinalize(bitmapDestination) else { throw UIVerification.Failure(message: "Generated BMP encoding failed") }
                try webImage.write(to: webp, options: .withoutOverwriting)
                guard let icon = image.cropping(to: CGRect(x: 30, y: 30, width: 64, height: 64)) else {
                    throw UIVerification.Failure(message: "Could not draw the generated icon")
                }
                let iconPNG = NSMutableData()
                guard let pngWriter = CGImageDestinationCreateWithData(iconPNG, "public.png" as CFString, 1, nil) else {
                    throw UIVerification.Failure(message: "Could not encode the generated icon PNG")
                }
                CGImageDestinationAddImage(pngWriter, icon, nil)
                guard CGImageDestinationFinalize(pngWriter) else {
                    throw UIVerification.Failure(message: "Generated icon PNG encoding failed")
                }
                let payload = iconPNG as Data, byteCount = UInt32(payload.count)
                try payload.write(to: mislabeled, options: .withoutOverwriting)
                try payload.write(to: mislabeledPSD, options: .withoutOverwriting)
                // Wrap the same 64 px PNG in each single-image icon container.
                var windows = Data([0, 0, 1, 0, 1, 0, 64, 64, 0, 0, 1, 0, 32, 0])
                windows.append(contentsOf: withUnsafeBytes(of: byteCount.littleEndian, Array.init))
                windows.append(contentsOf: [22, 0, 0, 0])
                windows.append(payload)
                try windows.write(to: ico, options: .withoutOverwriting)
                var mac = Data("icns".utf8)
                mac.append(contentsOf: withUnsafeBytes(of: (byteCount + 16).bigEndian, Array.init))
                mac.append(contentsOf: "icp6".utf8)
                mac.append(contentsOf: withUnsafeBytes(of: (byteCount + 8).bigEndian, Array.init))
                mac.append(payload)
                try mac.write(to: icns, options: .withoutOverwriting)
                // PSD v1 with a 64 × 64 RGB composite, no resources or layers.
                var photoshop = Data("8BPS".utf8)
                photoshop.append(contentsOf: [0, 1, 0, 0, 0, 0, 0, 0, 0, 3])
                for dimension in [UInt32(64), UInt32(64)] {
                    photoshop.append(contentsOf: withUnsafeBytes(of: dimension.bigEndian, Array.init))
                }
                photoshop.append(contentsOf: [0, 8, 0, 3])
                photoshop.append(Data(count: 14)) // Empty sections and raw channel encoding.
                for component: UInt8 in [64, 96, 112] { photoshop.append(Data(repeating: component, count: 64 * 64)) }
                try photoshop.write(to: psd, options: .withoutOverwriting)
                if avifWriterAvailable {
                    guard let writer = CGImageDestinationCreateWithURL(avif as CFURL, "public.avif" as CFString, 1, nil) else {
                        throw UIVerification.Failure(message: "Could not prepare the generated AVIF fixture")
                    }
                    CGImageDestinationAddImage(writer, icon, nil)
                    guard CGImageDestinationFinalize(writer) else {
                        throw UIVerification.Failure(message: "Generated AVIF encoding failed")
                    }
                }
                var media = CGRect(x: 0, y: 0, width: 280, height: 180)
                guard let consumer = CGDataConsumer(url: pdf as CFURL),
                      let context = CGContext(consumer: consumer, mediaBox: &media, nil) else {
                    throw UIVerification.Failure(message: "Could not create generated PDF preview fixture")
                }
                context.beginPDFPage(nil)
                context.setFillColor(CGColor(red: 0.16, green: 0.42, blue: 0.8, alpha: 1))
                context.fill(CGRect(x: 20, y: 20, width: 240, height: 140))
                context.endPDFPage()
                context.closePDF()
                try FileManager().copyItem(at: pdf, to: providerPDF)
            }.value
            let previewURLs = [png, pdf, mislabeled, mislabeledPSD, document, wrongDocumentType, source, html, plist, providerDocument, providerPDF] + inlineRasters
            browser.displayedEntries += try await Task.detached {
                try previewURLs.map { try generatedRow(at: $0) }
            }.value
            browser.rawEntries = browser.displayedEntries
            browser.rowsByURL = Dictionary(uniqueKeysWithValues: browser.displayedEntries.enumerated().map { ($0.element.url, $0.offset) })
            let observedFiles = [text, document, providerDocument, providerPDF, wrongDocumentType, source, html, plist] + iconImages
            let before = try await Task.detached { try observedFiles.map { try Data(contentsOf: $0) } }.value
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.title = "Generated preview qualification"
            window.contentView = controller.view
            window.setContentSize(NSSize(width: 340, height: 480))
            window.orderFront(nil)
            let previousBinding = InterfacePresentation.shared.settings
            settings.interfaceSize = .init(150)
            InterfacePresentation.shared.bind(settings)
            InterfacePresentation.shared.register(controller.view)
            defer {
                controller.setEnabled(false); window.close()
                if let previousBinding { InterfacePresentation.shared.bind(previousBinding) }
            }
            var exactWindowCaptures = 0
            for (index, url) in [text, png, pdf].enumerated() {
                select(url)
                try await waitUntil("Known fixture native renderer admission") { controller.state == .previewing && controller.renderedURL == url }
                try require(controller.rendererAutostarts == false, "Inline renderer enabled automatic playback")
                try await Task.sleep(for: .milliseconds(1200))
                controller.view.layoutSubtreeIfNeeded()
                if let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                    controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
                    if let data = bitmap.representation(using: .png, properties: [:]) {
                        try await Task.detached { try data.write(to: owned.appendingPathComponent("inline-render-\(index).png"), options: .withoutOverwriting) }.value
                    }
                }
                do {
                    try await GlassVerification.captureOwnedWindow(window,
                        to: owned.appendingPathComponent("inline-render-\(index)-compositor.png"))
                    exactWindowCaptures += 1
                } catch {
                    // Preserve the view-cache evidence and report the capture
                    // limit. Never widen capture to the desktop or other apps.
                }
                controller.endSession()
                try require(controller.hasReleasedSession, "Native renderer did not close/release on session end")
            }
            for (url, size) in [(providerPDF, NSSize(width: 2_048, height: 1_317)), (providerDocument, NSSize(width: 96, height: 64))] {
                select(url)
                try await waitUntil("Resident provider item uses bounded native Preview") { controller.state == .previewing }
                try require(controller.renderedRasterSize == size && controller.renderedURL == nil,
                            "Resident provider \(url.pathExtension) needs \(size) checked pixels without a URL handoff; found \(String(describing: controller.renderedRasterSize))")
            }
            checks.append("Resident provider PDF and document previews render from verified local data without a second action or system URL handoff")
            for (url, expected) in [(source, sourceText), (html, htmlSource)] {
                select(url)
                try await waitUntil("Recognized source rendered as native text") { controller.state == .previewing }
                guard let preview = UIVerification.viewTree(from: controller.view).compactMap({ $0 as? TextPreviewView }).first,
                      let layout = preview.textView.layoutManager else {
                    throw UIVerification.Failure(message: "The checked source did not use the shared native text preview")
                }
                let textView = preview.textView
                let token = (expected as NSString).range(of: url == source ? "project" : "html")
                try require(textView.string.utf16.elementsEqual(expected.utf16) && !textView.isEditable && textView.isSelectable
                    && textView.isAutomaticLinkDetectionEnabled == false && controller.renderedURL == nil
                    && layout.temporaryAttribute(.foregroundColor, atCharacterIndex: token.location, effectiveRange: nil) is NSColor,
                    "Selected UTF-8 source lost exact bytes, syntax colors, or its passive text renderer")
                if url == source {
                    let labels = UIVerification.viewTree(from: controller.view).compactMap { $0 as? NSTextField }
                    guard let fileLabel = labels.first(where: { $0.stringValue == source.lastPathComponent }),
                          let caption = labels.first(where: { $0.stringValue == "Source text" }) else {
                        throw UIVerification.Failure(message: "Missing in-pane source preview labels")
                    }
                    try require(fileLabel.font?.pointSize == 21 && caption.font?.pointSize == 18 && textView.font?.pointSize == 18,
                                "Enlarged preview typography did not follow its actual scale")
                    settings.interfaceSize = .standard
                    try require(fileLabel.font?.pointSize == 14 && caption.font?.pointSize == 12 && textView.font?.pointSize == 12
                        && textView.string == expected && browser.selectedURLs == [url], "Preview scaling replaced source or lost selection")
                    settings.interfaceSize = .init(150)
                    window.contentView?.layoutSubtreeIfNeeded()
                    try await GlassVerification.captureOwnedWindow(window, to: owned.appendingPathComponent("inline-source-json.png"))
                }
                controller.endSession()
                try require(controller.hasReleasedSession, "Deselecting a source file retained the native text renderer")
            }
            select(plist)
            try await waitUntil("Binary property list rendered in the native text preview") { controller.state == .previewing }
            let plistViews = UIVerification.viewTree(from: controller.view)
            guard let xml = plistViews.compactMap({ $0 as? TextPreviewView }).first?.textView else {
                throw UIVerification.Failure(message: "The binary property list did not use the text canvas")
            }
            try require(xml.string.contains("<true/>") && xml.string.contains("Compass 🧭") && !xml.isEditable
                && xml.isSelectable && controller.renderedURL == nil && !controller.canEditSource(from: browser)
                && !controller.canEditLocalCopy(from: browser)
                && plistViews.compactMap { ($0 as? NSTextField)?.stringValue }.contains("Binary property list · XML preview"),
                "The binary property list gained an edit action or lost its format label")
            if let evidence {
                try await GlassVerification.captureOwnedWindow(window, to: evidence.appendingPathComponent("inline-binary-plist.png"))
            }
            controller.endSession()
            try require(controller.hasReleasedSession, "Deselecting the binary property list retained the renderer")
            let after = try await Task.detached { try observedFiles.map { try Data(contentsOf: $0) } }.value
            try require(before == after, "Explicit native previews changed generated source bytes")
            checks.append("Explicit generated text/PNG/PDF native Quick Look admission has autostart off, unchanged fixture bytes and close/recreate cleanup; retained view-cache and \(exactWindowCaptures) of 3 exact owned-window compositor captures require separate renderer fidelity/control inspection")
            checks.append("JSON and HTML source reuse the selectable read-only text canvas with syntax colors and exact generated bytes. HTML uses native text with no resource renderer.")
            checks.append("A binary property list renders typed XML as selectable read-only text without a Quick Look handoff or editing the file.")
            checks.append("Local Preview metadata and source text scale in place from 100 to 150 percent without losing the selected file or renderer")

            for url in inlineRasters {
                select(url)
                try await waitUntil("Owned raster inline preview for \(url.pathExtension)") { controller.state == .previewing }
                try require(controller.renderedRasterSize == NSSize(width: 64, height: 64) && controller.renderedURL == nil,
                            "Unexpected decoded dimensions or a file path was sent to Quick Look")
                if url == ico {
                    try await GlassVerification.captureOwnedWindow(window, to: owned.appendingPathComponent("inline-raster-ico.png"))
                }
                if url == psd {
                    try await GlassVerification.captureOwnedWindow(window, to: owned.appendingPathComponent("inline-raster-psd.png"))
                }
            }
            for url in [mislabeled, mislabeledPSD] {
                select(url)
                try await waitUntil("Type mismatch returns metadata only") { controller.state == .metadataOnly }
                try require(controller.renderedRasterSize == nil && controller.renderedURL == nil,
                            "Mislabeled raster retained the previous preview or fell back to Quick Look")
            }
            let stale = FileEntry(url: ico, name: ico.lastPathComponent, kind: .file, byteCount: 1)
            guard case .metadataOnly = try await reader.prepareInlinePreview(stale) else {
                throw UIVerification.Failure(message: "Stale raster listing size was admitted")
            }
            select(document)
            try await waitUntil("Embedded OpenDocument thumbnail becomes visible") { controller.state == .previewing }
            try require(controller.renderedRasterSize == NSSize(width: 96, height: 64) && controller.renderedURL == nil,
                        "OpenDocument preview was not the declared embedded image")
            window.contentView?.layoutSubtreeIfNeeded()
            let imageButtons = UIVerification.viewTree(from: controller.view).compactMap { $0 as? NSButton }
            guard let fitted = controller.rasterMagnification, fitted > 0,
                  let zoom = imageButtons.first(where: { $0.accessibilityIdentifier() == "raster-preview-zoom-in" }),
                  let fit = imageButtons.first(where: { $0.accessibilityIdentifier() == "raster-preview-fit" }) else {
                throw UIVerification.Failure(message: "Inline image or native zoom controls are missing")
            }
            try require(controller.rasterFitsViewport && zoom.isEnabled && fit.isEnabled,
                        "Inline preview controls are unavailable for the admitted image")
            zoom.performClick(nil)
            try await waitUntil("Inline raster zooms without reopening the file") {
                controller.rasterMagnification.map { $0 > fitted } == true && !controller.rasterFitsViewport
            }
            fit.performClick(nil)
            try await waitUntil("Fit restores the inline preview magnification") {
                controller.rasterFitsViewport && controller.rasterMagnification.map { abs($0 - fitted) < 0.01 } == true
            }
            try await GlassVerification.captureOwnedWindow(window, to: owned.appendingPathComponent("inline-open-document.png"))
            select(wrongDocumentType)
            try await waitUntil("Mislabeled OpenDocument stays metadata only") { controller.state == .metadataOnly }
            try require(controller.renderedRasterSize == nil && controller.renderedURL == nil,
                        "An OpenDocument media mismatch reached either image renderer")
            controller.endSession()
            try await waitUntil("Owned raster closes and releases resources") { controller.hasReleasedSession }
            checks.append("Inline Preview shows ICO, ICNS, PSD and available AVIF pixels without opening a Quick Look path; changed metadata and mismatched file type stay metadata-only, and dismissal releases the renderer")
            checks.append("Inline Preview renders only the generated OpenDocument thumbnail, uses the same native Zoom and Fit controls as archive images, and refuses a mismatched package extension")

            settings.interfaceSize = .standard
            let grid = BrowserWindowController(settings: settings)
            guard let gridWindow = grid.window else { throw UIVerification.Failure(message: "Missing generated Icons window") }
            let icons = grid.browser
            icons.permitsBackgroundVerification = true
            icons.readVolumesForVerification = { [] }
            gridWindow.title = "File thumbnails · generated review"
            gridWindow.setContentSize(.init(width: 920, height: 540))
            gridWindow.center(); grid.showWindow(nil)
            defer { icons.suspendBrowser(); gridWindow.close() }
            icons.navigate(to: .directory(thumbnailFolder))
            try await waitUntil("Generated Icons folder lists every image") {
                !icons.isLoading && iconImages.allSatisfy { icons.rowsByURL[$0] != nil }
            }
            icons.setPaneViewMode(.icons)
            try await waitUntil("Generated Icons mode presents its visible tiles") {
                icons.usesFileIcons && iconImages.allSatisfy { url in icons.iconBrowser.visibleEntries.contains { $0.url == url } }
            }
            func thumbnails() -> Set<URL> {
                Set(icons.iconBrowser.visibleItems.compactMap { $0.hasThumbnail ? $0.entry?.url : nil })
            }
            let expectedThumbnails = Set(iconImages)
            let renderedFormats = iconImages.map { $0.pathExtension.uppercased() }.joined(separator: ", ")
            try await waitUntil("Generated \(renderedFormats) become visible thumbnails") { thumbnails() == expectedThumbnails }
            try require(icons.iconBrowser.visibleItems.allSatisfy { !$0.hasThumbnail || $0.fileImage.contentTintColor == nil },
                        "Selection tint replaced the rendered thumbnail")
            try await GlassVerification.captureOwnedWindow(gridWindow, to: owned.appendingPathComponent("icon-thumbnails.png"))
            let thumbnailOwner = icons.iconBrowser.thumbnails
            let thumbnailReader = thumbnailOwner.load
            var refreshed: Set<URL> = []
            thumbnailOwner.load = { entry, folder in
                refreshed.insert(entry.url)
                if entry.url == png { return nil }
                return try await thumbnailReader?(entry, folder)
            }
            defer { thumbnailOwner.load = thumbnailReader }
            icons.refresh(nil)
            try require(icons.isBackgroundRefreshing && thumbnails() == expectedThumbnails,
                        "Refresh cleared the current thumbnail presentation before checking the folder")
            try await waitUntil("Refreshed thumbnails use the current listing and retire a refused image") {
                !icons.isLoading && !icons.isBackgroundRefreshing && refreshed == expectedThumbnails
                    && thumbnails() == expectedThumbnails.subtracting([png])
            }
            thumbnailOwner.load = thumbnailReader
            icons.refresh(nil)
            try await waitUntil("The refreshed image returns after the next allowed read") { thumbnails() == expectedThumbnails }
            settings.showsFileThumbnails = false; icons.applyDisplayPreferences()
            try await waitUntil("Thumbnail preference retires visible images") { thumbnails().isEmpty }
            settings.showsFileThumbnails = true; icons.applyDisplayPreferences()
            try await waitUntil("Thumbnail preference rebuilds visible images") { thumbnails() == expectedThumbnails }
            icons.setPaneViewMode(.list)
            try await waitUntil("Leaving Icons retires its preview items") { thumbnails().isEmpty }
            let afterThumbnails = try await Task.detached { try observedFiles.map { try Data(contentsOf: $0) } }.value
            try require(before == afterThumbnails, "Visible native thumbnails changed source files")
            checks.append("Icons renders \(renderedFormats) in the ordinary folder view, with the preference and mode fallback and identical source bytes")
            checks.append("Folder Refresh keeps existing thumbnail pixels while checking the new listing, then drops a refused image and retries it on the next allowed refresh")
            try await verifyKeyboardPreview(in: grid, source: source, nativeDocument: pdf, icon: ico, onlineOnly: onlineOnly,
                                            providerDocument: providerDocument, evidence: evidence)
            checks.append("A local folder lists the number of online-only items. Its native filter combines availability and filename, preserves a visible selection and clears back to the full listing without downloading")
            checks.append("The online-only context command opens Preview on the selected row with no external open or download")
            checks.append("F6 and Shift-F6 reach source, Edit in Traverse, native PDF and image Preview controls, protect file commands while reading, and return focus when Preview closes")
            checks.append("A stale online-only file offers both Finder and Check Availability by keyboard. The checked body and row update in place, preserving the folder visit and selection.")
            checks.append("Ordinary Open uses the bounded cloud viewer. Edit a Local Copy opens the checked save chooser directly, cancels on focus loss and refreshes the destination pane. Cold Undo preserves the original.")
            checks.append("Revealing a provider item in Finder checks that same file and shows its embedded thumbnail when ready without another Traverse action or a Quick Look path.")
            checks.append("The native source Preview opens the checked file in the shared editor, preserves its bytes, and returns to the same selection on close")
            checks.append("F6 and Shift-F6 reach folder recovery controls with and without visible rows. Retry and returning from Finder reload the same visit and restore file-list focus. Navigation drops a pending handoff.")
        } else {
            checks.append("System document renderers and extended body checks require their explicit generated-fixture run.")
            if let evidence {
                try await verifyStructureLayout(to: evidence)
                checks.append("Native document structure filters nested fields and retains source navigation and disclosure in wide Light and stacked Dark layouts. One Undo restores the exact draft after a key rename.")
                checks.append(try EditorSettingsAppChecks.sqlOutlineCheck())
                checks.append(try EditorSettingsAppChecks.propertyListKeyCheck())
                checks.append(try EditorSettingsAppChecks.propertyListBooleanCheck())
                checks.append(try EditorSettingsAppChecks.incompleteJSONStructureCheck())
                checks.append(try await EditorSettingsAppChecks.tomlStructureCheck())
                checks.append(try EditorSettingsAppChecks.iniStructureCheck())
                checks.append(try await EditorSettingsAppChecks.yamlBlockStructureCheck())
                checks.append(try await EditorSettingsAppChecks.xmlElementStructureCheck())
                checks.append(try EditorSettingsAppChecks.gitIgnoreRulesCheck())
                checks.append(try EditorSettingsAppChecks.gitAttributesRulesCheck())
                checks.append(try EditorSettingsAppChecks.makefileTargetsCheck())
                checks.append(try EditorSettingsAppChecks.javaPropertiesStructureCheck())
                checks.append(try await EditorSettingsAppChecks.appleStringsStructureCheck())
                checks.append(try EditorSettingsAppChecks.stringCatalogChoiceCheck())
                checks.append(try EditorSettingsAppChecks.markdownLinkChoiceCheck())
                checks.append(try EditorSettingsAppChecks.schemaCompletionFilterCheck())
                checks.append(try EditorSettingsAppChecks.styledPreviewCopyCheck())
                checks.append(try EditorSettingsAppChecks.markdownPreviewLineAnchorsCheck())
                checks.append(try EditorSettingsAppChecks.markdownTableRowCheck())
                checks.append(try await EditorSettingsAppChecks.markdownUnderlinedHeadingsCheck())
                checks.append(try await EditorSettingsAppChecks.outlineCaretCheck(at: evidence))
                checks.append(try await EditorSettingsAppChecks.openEditorProblemsCheck())
                checks.append(try await EditorSettingsAppChecks.problemsSidebarCheck(at: owned))
                checks.append(try EditorSettingsAppChecks.htmlTextBoundariesCheck())
                checks.append(try EditorSettingsAppChecks.editorFontPreferencesCheck())
                checks.append(try await EditorSettingsAppChecks.nameCompletionHandoffCheck())
                checks += try await verifyArchiveFolderRefresh(in: owned)
                checks.append(try await TARMemberVerification.checkUnshownXZAddition(in: owned))
            }
        }
        controller.setEnabled(false)
        browser.rawEntries = []
        browser.displayedEntries = []
        browser.rowsByURL = [:]
        browser.renderFilePresentation(selection: [])
        let onlineFolder = LocalStorageError.onlineOnly
        browser.accessDiagnostic = FolderAccessDiagnostic.describe(onlineFolder)
        browser.loadError = onlineFolder.userMessage
        browser.refreshStatus()
        let folderActions = browser.overlayActions.arrangedSubviews.compactMap { $0 as? NSButton }
        try require(!browser.overlay.isHidden && !browser.overlayActions.isHidden
            && browser.overlayTitle.stringValue == "This folder is online only"
            && folderActions.filter { !$0.isHidden }.map(\.title) == ["Retry", "Open in Finder"],
            "An online-only folder did not present its Finder and Retry actions")
        browser.accessDiagnostic = .missing
        browser.loadError = LocalStorageError.notFound.userMessage
        browser.refreshStatus()
        try require(browser.overlayTitle.stringValue == "Unable to load this folder"
            && folderActions.filter { !$0.isHidden }.map(\.title) == ["Retry", "Choose Folder…"],
            "The online-only actions leaked into the ordinary folder error")
        checks.append("A cloud folder that needs downloading presents Finder and Retry instead of a privacy error")
        browser.suspendBrowser()
        return checks
    }

    private static func verifyArchiveFolderRefresh(in owned: URL) async throws -> [String] {
        let section = owned.appendingPathComponent("Archive Section", isDirectory: true)
        let rootFile = owned.appendingPathComponent("Root.txt")
        let payload = Data("Generated archive folder refresh\n".utf8)
        try await Task.detached {
            try FileManager().createDirectory(at: section, withIntermediateDirectories: false)
            for file in [rootFile, section.appendingPathComponent("Rules.txt"), section.appendingPathComponent("Notes.txt")] {
                try payload.write(to: file, options: .withoutOverwriting)
            }
        }.value
        let writer = RecoverableFileOperations(journalDirectory: owned.appendingPathComponent("archive-history"),
            strictPortableTARCreationPolicy: .developmentExactSource)
        func create(_ source: URL, name: String, tar: Bool) async throws -> URL {
            let observed = try await writer.observeSelection([source])
            let plan = tar
                ? try await writer.prepareTARCreation(sources: [source], parent: owned, name: name, observing: observed)
                : try await writer.prepareZIPCreation(sources: [source], parent: owned, name: name, observing: observed)
            let result = await writer.performArchiveCreation(plan)
            try require(result.result.disposition == .succeeded, "Could not author the generated Refresh archive")
            return plan.destination
        }
        func replace(_ archive: URL, with replacement: URL) async throws {
            try await Task.detached {
                try FileManager().moveItem(at: archive, to: archive.appendingPathExtension("previous"))
                try FileManager().moveItem(at: replacement, to: archive)
            }.value
        }
        let settings = BrowserSettings(persist: false)
        let browser = BrowserViewController(settings: settings)
        let zip = ArchiveBrowserModel(settings: settings, reader: ZIPArchiveReader())
        let tar = TARBrowserModel(settings: settings, reader: TARArchiveReader())
        let z = try await create(section, name: "Refresh.zip", tar: false)
        let t = try await create(section, name: "Refresh.tar", tar: true)
        let tarText = Data("Generated comparison with different TAR text\r\n".utf8)
        do {
            zip.open(z, from: browser)
            try await waitUntil("Generated ZIP root") { zip.viewIsCurrent && !zip.isLoading && !zip.isPaging }
            guard let zipFolder = zip.visibleItems.first?.folder else { throw UIVerification.Failure(message: "Missing generated ZIP folder") }
            zip.navigate(zipFolder)
            try await waitUntil("Generated ZIP folder") { zip.viewIsCurrent && zip.visibleItems.count == 2 }
            let zipOrder = ZIPArchiveOrder(.name, descending: true)
            try require(zip.order(by: zipOrder), "Could not set the generated ZIP folder order")
            try await waitUntil("Generated ZIP descending order") { zip.viewIsCurrent && zip.ordering == zipOrder }
            zip.filter = "Rules"
            try await waitUntil("Generated ZIP filter") { zip.viewIsCurrent && zip.visibleItems.map(\.name) == ["Rules.txt"] }
            let zipMember = zip.visibleItems.first?.id
            zip.refresh()
            try await waitUntil("ZIP refresh keeps its folder and filter") {
                zip.viewIsCurrent && zip.breadcrumbs.last?.name == section.lastPathComponent && zip.filter == "Rules" && zip.ordering == zipOrder
                    && zip.visibleItems.map(\.name) == ["Rules.txt"] && zip.visibleItems.first?.id != zipMember
            }
            try await replace(z, with: create(rootFile, name: "Replacement.zip", tar: false))
            zip.refresh()
            try await waitUntil("ZIP refresh returns to root when the folder was removed") {
                zip.viewIsCurrent && zip.filter.isEmpty && zip.breadcrumbs.count == 1 && zip.visibleItems.map(\.name) == ["Root.txt"]
            }

            tar.open(t, from: browser)
            try await waitUntil("Generated TAR root") { tar.current && !tar.busy }
            guard let tarFolder = tar.items.first?.folder else { throw UIVerification.Failure(message: "Missing generated TAR folder") }
            tar.visit(tarFolder)
            try await waitUntil("Generated TAR folder") { tar.current && tar.items.count == 2 }
            let tarOrder = TARArchiveOrder(.name, descending: true)
            tar.order(by: tarOrder)
            try await waitUntil("Generated TAR descending order") { tar.current && tar.order == tarOrder }
            tar.query = "Rules"
            try await waitUntil("Generated TAR filter") { tar.current && tar.items.map(\.name) == ["Rules.txt"] }
            let tarMember = tar.items.first?.id
            tar.refresh()
            try await waitUntil("TAR refresh keeps its folder and filter") {
                tar.current && tar.breadcrumbs.last?.name == section.lastPathComponent && tar.query == "Rules" && tar.order == tarOrder
                    && tar.items.map(\.name) == ["Rules.txt"] && tar.items.first?.id != tarMember
            }
            try await Task.detached { try tarText.write(to: rootFile) }.value
            try await replace(t, with: create(rootFile, name: "Replacement.tar", tar: true))
            tar.refresh()
            try await waitUntil("TAR refresh returns to root when the folder was removed") {
                tar.current && tar.query.isEmpty && tar.breadcrumbs.count == 1 && tar.items.map(\.name) == ["Root.txt"]
            }
        } catch {
            await zip.closeAndDrain(); await tar.closeAndDrain()
            throw error
        }
        await zip.closeAndDrain(); await tar.closeAndDrain()
        try await verifyArchivePaneComparison(left: z, right: t, expecting: (payload, tarText))
        return ["Standalone ZIP and TAR refresh keep a surviving folder and name filter with fresh member identities, and return to the root if that folder disappeared.",
                "Pane comparison opens exact ZIP, TAR and resident cloud-folder text. A replaced file during the final archive check cannot publish a comparison.",
                "The archive divider compares complete immediate ZIP and TAR listings as read-only metadata.",
                "The shared footer offers a whole-archive check, distinguishes ZIP content checks from TAR readability, and follows archive selections and cached volumes at different Interface Sizes.",
                "A local-to-iCloud pane offer binds the listed file and remains current while the receiving pane takes focus. A changed source selection retires it."]
    }

    private static func verifyArchivePaneComparison(left zip: URL, right tar: URL,
                                                    expecting bytes: (Data, Data)) async throws {
        let settings = BrowserSettings(persist: false)
        settings.motion.mode = .off
        settings.reviewsRecoveryAtStartup = false
        let owner = BrowserWindowController(settings: settings), workspace = owner.workspace, left = owner.browser
        func configure(_ browser: BrowserViewController) {
            browser.permitsBackgroundVerification = true
            browser.folderAccess = FolderAccessController(stateDirectory: nil)
            browser.readVolumesForVerification = { [] }
        }
        configure(left)
        workspace.willStartBrowserForVerification = { configure($0) }
        workspace.sessionReady = true
        defer { owner.suspendBrowsing(); owner.close() }
        left.navigate(to: .archive(try ArchiveLocation(source: zip, format: .zip)))
        try require(workspace.splitActive(at: .trailing, showing: .archive(try ArchiveLocation(source: tar, format: .tar))),
                    "Could not open the generated archive comparison pane")
        let right = workspace.activeBrowser
        try await waitUntil("Both unshown archive catalogs open") {
            [left, right].allSatisfy { $0.currentArchive?.current == true && $0.currentArchive?.table?.numberOfRows == 1 }
        }
        try require(workspace.canPerformDividerAction(.compareArchiveListings)
                    && right.folderComparisonTitle == "Compare Archive Listings…"
                    && workspace.performDividerAction(.compareArchiveListings),
                    "Two checked archive folders did not admit a listing comparison")
        let escaped = ArchiveFolderListing.displayName("\u{FEFF}Record\u{2028}separator\u{2029}end")
        try require(escaped == #"\u{FEFF}Record\u{2028}separator\u{2029}end"#,
                    "An archive name could be interpreted as encoding or a separate listing row")
        guard let listingReview = workspace.textComparisonWindow else {
            throw UIVerification.Failure(message: "The archive listing comparison did not open")
        }
        do {
            try await waitUntil("The archive listing comparison is ready") {
                !listingReview.preparing && listingReview.planForVerification != nil
            }
            let plan = listingReview.planForVerification
            try require(plan?.before.encoded == Data("Root.txt\tFile\t\(bytes.0.count) bytes\n".utf8)
                        && plan?.current.encoded == Data("Root.txt\tFile\t\(bytes.1.count) bytes\n".utf8)
                        && plan?.changes.count == 1
                        && listingReview.labels.detail.contains("Matching rows do not verify file contents")
                        && !listingReview.beforeSurface.textView.isEditable && !listingReview.currentSurface.textView.isEditable,
                        "The archive listing comparison changed pane order, recorded sizes or read-only state")
        } catch { await listingReview.closeAndDrain(); throw error }
        await listingReview.closeAndDrain()
        try await waitUntil("The archive footer offers whole-archive checks") {
            left.statusContext.stringValue == "CRC and length checks available"
                && right.statusContext.stringValue == "Readability check · No per-file checksums"
                && [left, right].allSatisfy { !$0.statusContextButton.isHidden && $0.statusContextButton.title == "Check Archive" }
        }
        left.currentArchive?.checkContents()
        left.refreshStatus()
        try require(left.statusContext.stringValue.hasPrefix("ZIP · Checking") && left.statusContextButton.isHidden,
                    "The ZIP footer offered another check while checking was active")
        try await waitUntil("The ZIP check reports the verified file count") {
            left.statusContext.stringValue == "1 file passed content checks"
                && !left.statusContextButton.isHidden && left.statusContextProgress.isHidden
        }
        right.currentArchive?.checkContents()
        right.refreshStatus()
        try require(right.statusContext.stringValue == "TAR · Checking readability…" && right.statusContextButton.isHidden,
                    "The TAR footer did not distinguish its readability check")
        try await waitUntil("The TAR check describes the readability result") {
            right.statusContext.stringValue.hasPrefix("TAR readable")
                && right.statusContext.stringValue.hasSuffix("No per-file checksums")
                && !right.statusContextButton.isHidden
        }
        left.currentArchive?.table?.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(!workspace.canPerformDividerAction(.compareText), "One archive selection admitted a comparison")
        right.currentArchive?.table?.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(right.canCompareTextFiles && right.textComparisonTitle == "Compare Text with Other Pane…"
                    && workspace.canPerformDividerAction(.compareText), "The browser omitted two selected archive members")
        try await waitUntil("Both selected archive members reach their footer") {
            left.statusContext.stringValue.contains(" packed")
                && right.statusContext.stringValue.hasSuffix(FileSizeText.unsigned(UInt64(bytes.1.count)))
                && workspace.footerHeight?.constant == right.statusFooterHeight(showsOperation: false)
        }
        right.compareTextFiles(nil)
        guard let review = workspace.textComparisonWindow else { throw UIVerification.Failure(message: "The archive comparison did not open") }
        do {
            try await waitUntil("Read-only archive comparison is ready") { !review.preparing && review.planForVerification != nil }
            let plan = review.planForVerification
            try require(plan?.before.encoded == bytes.0 && plan?.current.encoded == bytes.1 && plan?.changes.count == 1
                        && review.labels.left.contains(zip.lastPathComponent) && review.labels.right.contains(tar.lastPathComponent)
                        && !review.beforeSurface.textView.isEditable && !review.currentSurface.textView.isEditable,
                        "The comparison lost exact bytes, pane order, or read-only presentation")
            try await Task.detached {
                let original = try Data(contentsOf: zip)
                try FileManager().moveItem(at: zip, to: zip.appendingPathExtension("before-comparison"))
                try original.write(to: zip, options: .withoutOverwriting)
            }.value
            review.refresh()
            try await waitUntil("A replaced archive is refused") { !review.preparing && review.status.contains("previous snapshot") }
            try require(review.planForVerification?.snapshot == plan?.snapshot && !review.hasWorkForVerification,
                        "Refresh adopted a replacement archive or left work running")
        } catch { await review.closeAndDrain(); throw error }
        await review.closeAndDrain()
        try require(workspace.performDividerAction(.compareArchiveListings), "The retained archive listing could not be checked")
        guard let staleListing = workspace.textComparisonWindow else {
            throw UIVerification.Failure(message: "No listing comparison for the replaced archive")
        }
        do {
            try await waitUntil("The listing refuses an exact-byte archive replacement") {
                !staleListing.preparing && !staleListing.hasWorkForVerification
            }
            try require(staleListing.planForVerification == nil && staleListing.status.contains("An archive changed"),
                        "The archive listing comparison published a replaced source's cached metadata")
        } catch { await staleListing.closeAndDrain(); throw error }
        await staleListing.closeAndDrain()

        let cloud = zip.deletingLastPathComponent().appendingPathComponent("CloudStorage/Generated Sync", isDirectory: true)
        let localFile = cloud.appendingPathComponent("Local Notes.txt")
        let content = Data("Resident comparison text 🧭\n".utf8)
        try await Task.detached {
            try FileManager().createDirectory(at: cloud, withIntermediateDirectories: true)
            try content.write(to: localFile, options: .withoutOverwriting)
        }.value
        workspace.activate(left)
        left.navigate(to: .directory(cloud))
        try await waitUntil("The generated resident sync file is listed") { !left.isLoading && left.rowsByURL[localFile] != nil }
        left.setFileSelection([localFile]); left.fileSelectionDidChange(); left.focusBrowserContent()
        guard let row = left.rowsByURL[localFile] else { throw UIVerification.Failure(message: "The generated resident file disappeared") }
        let resident = left.displayedEntries[row]
        left.displayedEntries[row] = .init(url: localFile, name: resident.name, kind: .file,
            byteCount: resident.byteCount, modifiedAt: resident.modifiedAt, isDataless: true)
        try require(!workspace.canPerformDividerAction(.compareText) && !left.canCompareTextFiles,
                    "A selected online-only file offered a body comparison")
        left.displayedEntries[row] = resident
        let action = #selector(BrowserViewController.compareTextFiles(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: left)) else {
            throw UIVerification.Failure(message: "The selected file lost its archive comparison command")
        }
        try require(left.canCompareTextFiles && left.validateMenuItem(menu) && NSApp.sendAction(action, to: left, from: menu),
                    "The File menu refused the resident cloud-folder and archive selection")
        guard let mixed = workspace.textComparisonWindow else { throw UIVerification.Failure(message: "No mixed text comparison opened") }
        do {
            try await waitUntil("Mixed text comparison finishes") { !mixed.preparing && mixed.planForVerification != nil }
            let plan = mixed.planForVerification
            try require(plan?.before.encoded == content && plan?.current.encoded == bytes.1
                && mixed.labels.left == localFile.lastPathComponent && mixed.labels.right.contains(tar.lastPathComponent)
                && !mixed.beforeSurface.textView.isEditable && !mixed.currentSurface.textView.isEditable
                && left.selectedURLs == [localFile] && right.currentArchive?.selectedCount == 1,
                "Mixed comparison changed pane order, bytes, edit authority, or selection")
            try await Task.detached {
                try FileManager().moveItem(at: localFile, to: localFile.appendingPathExtension("previous"))
                try content.write(to: localFile, options: .withoutOverwriting)
            }.value
            mixed.refresh()
            try await waitUntil("A replacement resident file keeps the old comparison") {
                !mixed.preparing && mixed.status.contains("previous snapshot")
            }
            try require(mixed.planForVerification?.snapshot == plan?.snapshot, "Refresh silently adopted a different selected file")
        } catch { await mixed.closeAndDrain(); throw error }
        await mixed.closeAndDrain()

        left.refresh(nil)
        try await waitUntil("A fresh selection is available after the test replacement") {
            !left.isLoading && !left.isBackgroundRefreshing && left.orderingTask == nil && left.rowsByURL[localFile] != nil
        }
        guard let freshRow = left.rowsByURL[localFile], let parent = owner.window,
              let member = right.currentArchive?.selectedTextForPaneComparison else {
            throw UIVerification.Failure(message: "The mixed comparison did not retain its generated sources")
        }
        let retained = localFile.appendingPathExtension("before-final-observation")
        let replacingDuringProbe = ArchiveTextComparisonMember(archive: member.archive, path: member.path,
            read: member.read, sourceIsCurrent: {
                guard await member.sourceIsCurrent() else { return false }
                return await Task.detached {
                    do {
                        try FileManager().moveItem(at: localFile, to: retained)
                        try content.write(to: localFile, options: .withoutOverwriting)
                        return true
                    } catch { return false }
                }.value
            })
        ArchiveTextReview.show(replacingDuringProbe, file: left.displayedEntries[freshRow], archiveFirst: false,
            from: left, peerAccess: right.folderAccess, relativeTo: parent)
        guard let interrupted = workspace.textComparisonWindow else {
            throw UIVerification.Failure(message: "No generated comparison for the final-observation check")
        }
        do {
            try await waitUntil("A replacement during the final archive probe is refused") { !interrupted.hasWorkForVerification }
            let replaced = await Task.detached { FileManager().fileExists(atPath: retained.path) }.value
            try require(replaced && interrupted.planForVerification == nil && interrupted.status.contains("Select it again"),
                        "The generated comparison published text after its selected file changed during the archive check")
        } catch { await interrupted.closeAndDrain(); throw error }
        await interrupted.closeAndDrain()
        let volume = VolumeInfo(url: cloud, name: "Generated read-only volume", kind: .externalDisk, isReadOnly: true)
        left.readVolumesForVerification = { [volume] }
        left.goComputer(nil)
        try await waitUntil("Generated volume appears in This Mac") {
            left.showsComputerVolumes && !left.isLoading && left.volumeBrowser.tileCount == 1
        }
        left.volumeBrowser.setSelection([volume.url])
        try require(left.statusContext.stringValue == "Generated read-only volume · Mounted read-only"
            && workspace.footerHeight?.constant == left.statusFooterHeight(showsOperation: false),
            "The active footer did not replace its cloud context with the selected volume")
        let previousSettings = InterfacePresentation.shared.settings
        let originalSize = settings.interfaceSize
        InterfacePresentation.shared.bind(settings)
        defer {
            settings.interfaceSize = originalSize
            if let previousSettings { InterfacePresentation.shared.bind(previousSettings) }
        }
        let contextHeight = left.displayedStatusContextHeight
        let footerHeight = workspace.footerHeight?.constant ?? 0
        try require(contextHeight > 0 && footerHeight > contextHeight,
                    "The selected volume did not expand the shared footer before scaling")
        let enlarged = InterfaceSize(150)
        let scale = enlarged.scale / originalSize.scale
        settings.interfaceSize = enlarged
        try await waitUntil("The expanded footer scales both rows at 150 percent") {
            let currentFooter = workspace.footerHeight?.constant ?? 0
            return abs(left.displayedStatusContextHeight - contextHeight * scale) < 0.5
                && abs(currentFooter - footerHeight * scale) < 0.5
                && left.statusContext.stringValue.hasSuffix("Mounted read-only")
        }
        left.volumeBrowser.setSelection([])
        let collapsedHeight = (footerHeight - contextHeight) * scale
        try require(left.statusContext.isHidden && left.displayedStatusContextHeight == 0
                    && abs((workspace.footerHeight?.constant ?? 0) - collapsedHeight) < 0.5,
                    "A cleared drive selection left the context row expanded")

        let directory = zip.deletingLastPathComponent(), local = directory.appendingPathComponent("Root.txt")
        left.navigate(to: .directory(directory))
        try await waitUntil("The ordinary local pane file is listed for a copy offer") {
            !left.isLoading && left.orderingTask == nil && left.rowsByURL[local] != nil
        }
        left.setFileSelection([local]); left.fileSelectionDidChange(); left.focusBrowserContent()
        guard let offer = left.captureLocalFilesForICloudPaneCopy(),
              offer.urls == [local], offer.listedRow(for: local)?.hasListedFileIdentity == true else {
            throw UIVerification.Failure(message: "The normal local pane did not capture its listed selection")
        }
        workspace.activate(right)
        try require(offer.isCurrent, "Changing the active pane retired the still-current source selection")
        workspace.activate(left)
        left.setFileSelection([]); left.fileSelectionDidChange()
        try require(!offer.isCurrent && left.captureLocalFilesForICloudPaneCopy() == nil && left.iCloudPaneCopyDestinations.isEmpty,
                    "A changed selection or ordinary archive pane admitted an iCloud copy")
        try UIVerification.requireControlledWindowsHidden("Archive pane comparison")
    }

    private static func verifyStructureLayout(to output: URL) async throws {
        try UIVerification.requireControlledWindowsHidden("Editor Structure begins")
        let text = """
            {
              "route": "Compass 🧭",
              "options": { "enabled": true, "depth": [5, 12] },
              "notes": ["Review", "Ready"]
            }
            """
        guard let content = EditorDocumentPreview.prepare(text, format: .json, cancelled: { false }) else {
            throw UIVerification.Failure(message: "Could not prepare the generated JSON structure")
        }
        let surface = NativeTextEditorSurface(frame: .zero)
        surface.install(try TextDocumentValue.original(Data(text.utf8)))
        let viewport = EditorDocumentViewport(source: surface, surface: surface)
        let pane = EditorDocumentPreviewPane(format: .json, palette: surface.syntaxPalette)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1_080, height: 520), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = viewport
        defer { window.close() }
        viewport.install(pane, animated: false)
        pane.present(content, for: surface.generation)
        let field = (text as NSString).range(of: #""enabled""#).location
        let route = (text as NSString).range(of: #""route""#).location
        try require(pane.reveal(sourceLine: 3, sourceOffset: field, generation: surface.generation)
            && pane.structure?.selectedSource?.offset == field, "Structure did not select the generated property")
        guard let outline = pane.structure, let selected = outline.item(atRow: outline.selectedRow),
              let branch = outline.parent(forItem: selected) else {
            throw UIVerification.Failure(message: "Missing generated nested structure branch")
        }
        let saved = EditorSavedTextBaseline(id: UUID(), text: text.replacingOccurrences(of: "enabled\": true", with: "enabled\": false"))
        let marks = try EditorTextComparison.unsavedLines(from: saved, to: text, index: .init(text), cancelled: { false })
        pane.present(content, for: surface.generation, lineChanges: marks)
        let mark = outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: true) as? NSTextField
        try require(mark?.stringValue.hasPrefix("•  ") == true && mark?.toolTip?.contains("Unsaved change on line 3.") == true
            && outline.selectedSource?.offset == field, "Structure did not mark the changed line in place")
        let command = NSMenuItem()
        let allRows = outline.numberOfRows
        pane.performFind(.showFindInterface, sender: command)
        guard let changed = UIVerification.viewTree(from: pane).first(where: {
            $0.accessibilityIdentifier() == "editor-preview-changed-lines"
        }) as? NSButton, let changeAction = changed.action else {
            throw UIVerification.Failure(message: "Missing Structure changed-line filter")
        }
        func filter(_ text: String) throws {
            pane.filterField.stringValue = text
            guard let action = pane.filterField.action,
                  NSApp.sendAction(action, to: pane.filterField.target, from: pane.filterField) else {
                throw UIVerification.Failure(message: "Structure search field could not submit its current value")
            }
        }
        changed.state = .on
        try require(changed.isEnabled && NSApp.sendAction(changeAction, to: changed.target, from: changed)
            && outline.filtersChangedLines && outline.numberOfRows < allRows && outline.selectedSource?.offset == field,
            "Changed rows did not preserve the selected changed property and its branch")
        try filter("Compass")
        try require(outline.matchCount == 0 && outline.numberOfRows == 0 && !pane.canGoToSource,
            "A name match on an unchanged line bypassed the changed-line filter")
        try filter("enabled")
        pane.performFind(.nextMatch, sender: command)
        try require(outline.matchCount == 1 && outline.numberOfRows > 1 && outline.selectedSource?.offset == field,
            "Combined filters did not keep the matching property and its ancestor")
        pane.present(nil, for: UUID())
        try require(outline.matchCount == 1 && !pane.canGoToSource,
            "Refreshing a draft emptied the filtered outline or kept its old source link active")
        pane.present(content, for: surface.generation, lineChanges: marks)
        try require(pane.reveal(sourceLine: 2, sourceOffset: route, generation: surface.generation)
            && outline.selectedSource?.offset == route && !outline.hasActiveFilter && changed.state == .off,
            "An explicit reveal did not clear the combined filters to reach the exact source")
        pane.performFind(.hideFindInterface, sender: command)
        try require(pane.reveal(sourceLine: 3, sourceOffset: field, generation: surface.generation),
            "Structure did not restore access to the changed property")
        try require(outline.canChangeDisclosure(.collapseAll), "Loaded Structure did not offer bulk collapse")
        outline.changeDisclosure(.collapseAll)
        try require(outline.numberOfRows < allRows && outline.selectedSource != nil && outline.selectedSource?.offset != field
            && outline.canChangeDisclosure(.expandAll), "Collapse All did not select the visible root")
        outline.changeDisclosure(.expandAll)
        try require(outline.numberOfRows == allRows && !outline.canChangeDisclosure(.expandAll)
            && pane.reveal(sourceLine: 3, sourceOffset: field, generation: surface.generation),
            "Expand All did not restore exact child navigation")
        pane.present(content, for: surface.generation)
        let cleared = outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: true) as? NSTextField
        try require(cleared?.stringValue.hasPrefix("•  ") == false && cleared?.toolTip?.contains("Unsaved change") == false
            && outline.selectedSource?.offset == field, "A new saved baseline left an old Structure marker or lost selection")
        outline.collapseItem(branch)
        let rowCount = outline.numberOfRows
        pane.performFind(.showFindInterface, sender: command)
        try filter("enabled")
        try require(outline.numberOfRows < rowCount && outline.matchCount == 1
            && outline.isItemExpanded(branch) && pane.canFind(.nextMatch) && !pane.canFind(.showReplaceInterface)
            && !outline.canChangeDisclosure(.collapseAll),
            "Structure search did not expose only the matching branch")
        pane.performFind(.nextMatch, sender: command)
        try require(outline.selectedSource?.offset == field, "Structure search did not select the exact nested field")
        func shownFindColor() -> NSColor? {
            guard let row = outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: true) as? NSTextField else { return nil }
            let match = (row.stringValue as NSString).range(of: "enabled")
            guard match.location != NSNotFound else { return nil }
            return row.attributedStringValue.attribute(.backgroundColor, at: match.location, effectiveRange: nil) as? NSColor
        }
        try require(shownFindColor() == EditorFindHighlights.attributedBackground(.systemBlue), "Structure ignored the default Find color")
        outline.updateFindColor(.systemTeal)
        try require(shownFindColor() == EditorFindHighlights.attributedBackground(.systemTeal)
            && outline.selectedSource?.offset == field && outline.matchCount == 1,
            "Changing the Find color retargeted the selected row or did not restyle the match")
        try filter("No matching property")
        try require(outline.matchCount == 0 && outline.numberOfRows == 0 && !pane.canGoToSource,
            "Structure search left a stale link in an empty result")
        pane.performFind(.hideFindInterface, sender: command)
        try require(outline.numberOfRows == rowCount && !outline.isItemExpanded(branch),
            "Clearing search did not restore the user's closed branch")
        pane.performFind(.showFindInterface, sender: command)
        try filter("COMPASS")
        pane.performFind(.nextMatch, sender: command)
        try require(outline.selectedSource?.offset == route, "Structure search did not match a displayed value")
        pane.present(nil, for: UUID())
        try require(!pane.canGoToSource, "Earlier structure source link was still active during re-prepare")
        pane.present(content, for: surface.generation)
        try require(pane.reveal(sourceLine: 3, sourceOffset: field, generation: surface.generation)
            && outline.selectedSource?.offset == field && outline.filter.isEmpty,
            "Reveal did not recover the exact source link outside the current filter")
        pane.performFind(.hideFindInterface, sender: command)
        let layouts: [(CGFloat, BrowserAppearance, NSUserInterfaceLayoutOrientation, String)] = [
            (1_080, .light, .horizontal, "wide"), (590, .dark, .vertical, "stacked")
        ]
        for (width, appearance, orientation, label) in layouts {
            window.setContentSize(.init(width: width, height: 520))
            viewport.applyAppearance(appearance)
            viewport.layoutSubtreeIfNeeded()
            try require(viewport.orientation == orientation
                && !pane.bounds.isEmpty && !surface.bounds.isEmpty && pane.canGoToSource
                && pane.structure?.selectedSource?.offset == field,
                "\(label) editor layout lost the structure, selection or source")
            try await UIVerification.snapshot(window, to: output.appendingPathComponent("editor-structure-\(label).png"))
            if orientation == .vertical {
                pane.performFind(.showFindInterface, sender: command)
                try filter("enabled")
                viewport.layoutSubtreeIfNeeded()
                try require(!pane.filterField.isHiddenOrHasHiddenAncestor && pane.filterField.bounds.width > 120,
                    "The stacked structure filter could not fit its search field")
                try await UIVerification.snapshot(window, to: output.appendingPathComponent("editor-structure-filter.png"))
            }
        }
        let presentation = InterfacePresentation.shared
        guard let previousSettings = presentation.settings else {
            throw UIVerification.Failure(message: "Missing native interface settings for the Structure layout check")
        }
        guard let heading = UIVerification.viewTree(from: pane).compactMap({ $0 as? NSTextField })
            .first(where: { $0.stringValue == "JSON Structure" }) else {
            throw UIVerification.Failure(message: "Missing Structure heading")
        }
        let enlarged = BrowserSettings(persist: false)
        enlarged.interfaceSize = .init(150)
        presentation.register(viewport)
        presentation.bind(enlarged)
        do {
            defer { presentation.bind(previousSettings) }
            for (width, orientation) in [(1120 as CGFloat, NSUserInterfaceLayoutOrientation.horizontal), (720, .vertical)] {
                window.setContentSize(.init(width: width, height: 540))
                viewport.layoutSubtreeIfNeeded()
                let controls = [pane.filterField, changed, pane.followButton, pane.sourceButton, pane.revealButton] as [NSView]
                try require(viewport.orientation == orientation && outline.selectedSource?.offset == field && pane.canGoToSource,
                    "Changing Structure layout at 150% lost the filtered source")
                try require(heading.bounds.width >= heading.intrinsicContentSize.width - 1 && controls.allSatisfy { control in
                    let frame = pane.convert(control.bounds, from: control)
                    return !control.isHiddenOrHasHiddenAncestor && !frame.isEmpty && pane.bounds.contains(frame)
                } && pane.filterField.bounds.width > 120, "Structure heading or controls are clipped at 150% interface size")
                if orientation == .horizontal {
                    try await UIVerification.snapshot(window, to: output.appendingPathComponent("editor-structure-150.png"))
                }
            }
        }
        try require(outline.selectedJSONProperty == field, "The checked Structure property lost its rename anchor")
        let pointer = try LocalJSONPointer.containing(.init(location: field, length: 0), in: text, allowsComments: false)
        try require(pointer == .found("/options/enabled"), "The Structure row did not resolve its exact JSON pointer")
        guard let target = try LocalJSONStructure.renameTarget(in: text, at: field, allowsComments: false),
              let replacement = target.replacement(for: "active"), let undo = surface.textView.undoManager else {
            throw UIVerification.Failure(message: "The current native structure could not prepare its property edit")
        }
        let edited = (text as NSString).replacingCharacters(in: target.range, with: replacement)
        let value = try TextDocumentValue.edited(edited, format: surface.documentFormat)
        let edit = EditorIndentationReplacement(range: target.range, text: replacement,
            selection: .init(location: field, length: replacement.utf16.count))
        let generation = surface.generation
        try require(surface.applyTextReplacement(edit, expecting: value, action: "Rename JSON Property")
            && surface.generation != generation && surface.textView.string == edited && undo.canUndo,
            "Prepared property edit did not enter the native editor once")
        undo.undo()
        try UIVerification.requireControlledWindowsHidden("Editor Structure ends")
        try require(surface.textView.string == text, "One native Undo did not restore the original structured draft")
    }

    private static func verifyKeyboardPreview(in owner: BrowserWindowController, source: URL, nativeDocument: URL, icon: URL,
                                              onlineOnly: FileEntry, providerDocument: URL, evidence: URL?) async throws {
        guard let window = owner.window else { throw UIVerification.Failure(message: "Missing keyboard Preview window") }
        window.setContentSize(.init(width: 1_120, height: 620))
        window.makeKeyAndOrderFront(nil)
        try await waitUntil("Generated workspace owns the Preview keyboard journey") { window.isKeyWindow }
        let browser = owner.browser, workspace = owner.workspace
        let editorState = source.deletingLastPathComponent().appendingPathComponent("Editor State", isDirectory: true)
        let history = editorState.appendingPathComponent("history", isDirectory: true)
        let sourceText = try await Task.detached {
            try FileManager.default.createDirectory(at: editorState, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            return try String(contentsOf: source, encoding: .utf8)
        }.value
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            protecting: [editorState], activity: ApplicationFileActivity.beginOperation)
        let focus = String(UnicodeScalar(NSF6FunctionKey)!)
        let next = UIVerification.key(focus, code: 97, flags: [], window: window)
        let previous = UIVerification.key(focus, code: 97, flags: [.shift], window: window)
        browser.navigate(to: .directory(onlineOnly.url.deletingLastPathComponent()))
        try await waitUntil("Generated workspace folder is listed for online-file routing") { !browser.isLoading && browser.orderingTask == nil }
        browser.rawEntries.append(onlineOnly)
        browser.requestOrdering()
        try await waitUntil("Online-only information appears in the current listing") {
            browser.orderingTask == nil && browser.rowsByURL[onlineOnly.url] != nil
                && browser.status.stringValue.contains("1 online only")
        }
        browser.renderFilePresentation(selection: [onlineOnly.url])
        func chooseOnlineFilter(checked: Bool) -> Bool {
            guard let command = browser.folderFilter.displayedField.searchMenuTemplate?.item(withTitle: "Online-Only Items"),
                  command.state == (checked ? .on : .off), let action = command.action else { return false }
            return NSApp.sendAction(action, to: command.target, from: command)
        }
        try require(chooseOnlineFilter(checked: false), "The online-only filter was not available")
        try await waitUntil("Online-only filter keeps the selected visible item") {
            browser.orderingTask == nil && browser.displayedEntries == [onlineOnly]
                && browser.selectedURLs == [onlineOnly.url] && browser.status.stringValue.contains("Online only")
        }
        browser.filterField.stringValue = "another name"
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.filterField))
        try await waitUntil("Filename filter applies to online-only items and names the empty result") {
            browser.orderingTask == nil && browser.displayedEntries.isEmpty
                && browser.overlayTitle.stringValue == "No matching online-only items"
        }
        browser.filterField.stringValue = ""
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.filterField))
        try await waitUntil("Clearing the name filter preserves the availability filter") {
            browser.orderingTask == nil && browser.displayedEntries == [onlineOnly]
        }
        try require(chooseOnlineFilter(checked: true), "The online-only filter could not be cleared")
        try await waitUntil("Clearing the online-only filter returns the same full listing") {
            browser.orderingTask == nil && browser.displayedEntries.count == browser.rawEntries.count
                && !browser.showsOnlyOnlineItems && browser.rowsByURL[onlineOnly.url] != nil
        }
        browser.renderFilePresentation(selection: [onlineOnly.url])
        browser.focusBrowserContent()
        try require(!workspace.preview.isEnabled && browser.localOpenTarget(for: onlineOnly) == .traverse,
            "The online-only text fixture requires a closed Preview and the native editor preference")
        browser.table.keyDown(with: UIVerification.key(" ", code: 49, flags: [], window: window))
        try await waitUntil("Space opens bounded Preview for the selected online-only item") {
            workspace.preview.isEnabled && workspace.preview.contextNameForVerification == onlineOnly.name
                && actionButton("preview-reveal-online-item", in: workspace.preview)?.isHidden == false
        }
        try require(browser.quickLook.hasReleasedSession && browser.quickLook.previewURLs.isEmpty
            && workspace.preview.renderedURL == nil && browser.selectedURLs == [onlineOnly.url],
            "The online preview shortcut left system Quick Look or file content active")
        browser.table.keyDown(with: UIVerification.key(" ", code: 49, flags: [], window: window))
        try require(!workspace.preview.isEnabled && browser.selectedURLs == [onlineOnly.url],
            "A second Space did not dismiss the cloud Preview or preserve the selection")
        browser.focusBrowserContent()
        var externalOpens = [URL]()
        browser.defaultOpenForVerification = { externalOpens.append($0); return true }
        let originalPreference = browser.settings.editorPreferences
        defer {
            browser.defaultOpenForVerification = nil
            browser.settings.updateEditorPreferences(originalPreference)
        }
        let open = #selector(BrowserViewController.openSelection(_:))
        try require(NSApp.sendAction(open, to: browser, from: nil), "The ordinary Open command was unavailable")
        try await waitUntil("Ordinary Open reveals the online-only native text controls") {
            workspace.preview.isEnabled && workspace.preview.contextNameForVerification == onlineOnly.name
                && actionButton("preview-reveal-online-item", in: workspace.preview)?.isHidden == false
        }
        try require(externalOpens.isEmpty && workspace.preview.renderedURL == nil,
            "Native text Open delegated or presented unavailable file content")
        var externalPreference = originalPreference
        try externalPreference.setTarget(.systemDefault, forExtension: "txt")
        browser.settings.updateEditorPreferences(externalPreference)
        workspace.setPreviewEnabled(false)
        browser.focusBrowserContent()
        try require(NSApp.sendAction(open, to: browser, from: nil) && externalOpens == [onlineOnly.url]
            && !workspace.preview.isEnabled, "The user's explicit system Open preference was bypassed")
        browser.settings.updateEditorPreferences(originalPreference)
        browser.defaultOpenForVerification = nil
        let downloadMenu = BrowserMenus.fileContextMenu(target: browser)
        guard let item = downloadMenu.item(withTitle: "Show Download Options"), let action = item.action,
              NSApp.sendAction(action, to: browser, from: item) else {
            throw UIVerification.Failure(message: "The online-only selection did not offer its Download Options")
        }
        try await waitUntil("Download Options opens the selected file's Preview") {
            workspace.preview.isEnabled && workspace.preview.contextNameForVerification == onlineOnly.name
                && actionButton("preview-reveal-online-item", in: workspace.preview)?.isHidden == false
        }
        try require(NSApp.sendAction(action, to: browser, from: item) && workspace.preview.isEnabled
            && workspace.preview.renderedURL == nil && browser.selectedURLs == [onlineOnly.url],
            "Reopening the same Download Options toggled Preview or changed the selection")

        func showStaleProviderRow(_ file: URL) async throws {
            browser.navigate(to: .directory(file.deletingLastPathComponent()))
            try await waitUntil("Generated file is listed for the provider check") {
                !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[file] != nil
            }
            guard let row = browser.rowsByURL[file], let raw = browser.rawEntries.firstIndex(where: { $0.url == file }) else {
                throw UIVerification.Failure(message: "The generated provider file did not list")
            }
            let entry = browser.displayedEntries[row]
            let stale = try await Task.detached { try generatedRow(at: file, onlineOnly: true, matching: entry) }.value
            browser.displayedEntries[row] = stale
            browser.rawEntries[raw] = stale
            browser.renderFilePresentation(selection: [file]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            try await waitUntil("A stale provider row offers both explicit actions") {
                workspace.preview.state == .metadataOnly && workspace.preview.keyboardFocusTargets.count == 2
            }
        }
        let providerSource = providerDocument.deletingLastPathComponent().appendingPathComponent("Provider Settings.json")
        try await Task.detached {
            try Data(sourceText.utf8).write(to: providerSource, options: .withoutOverwriting)
        }.value
        let directory = source.deletingLastPathComponent()
        let autoRefresh = browser.settings.autoRefreshFolders
        browser.settings.autoRefreshFolders = false
        defer { browser.settings.autoRefreshFolders = autoRefresh }
        try require(workspace.splitActive(at: .bottom, showing: .directory(directory)),
                    "Could not open the checked copy destination in a generated pane")
        let copyPane = workspace.activeBrowser
        workspace.activate(browser)
        try await waitUntil("The generated copy destination pane is ready") {
            !copyPane.isLoading && copyPane.orderingTask == nil && copyPane.location == .directory(directory)
        }
        copyPane.setFileSelection([source])
        try await showStaleProviderRow(providerSource)
        guard let check = actionButton("preview-check-availability", in: workspace.preview),
              let finder = actionButton("preview-finder-download", in: workspace.preview) else {
            throw UIVerification.Failure(message: "Provider actions are missing")
        }
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === check,
                    "F6 did not reach Check Availability")
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === finder,
                    "F6 did not reach Reveal in Finder")
        try require(window.performKeyEquivalent(with: previous) && window.firstResponder === check,
                    "Shift-F6 did not return to Check Availability")
        if let evidence {
            try await UIVerification.snapshot(window, to: evidence.appendingPathComponent("preview-provider-availability.png"))
        }
        let readyText = "{\n  \"status\": \"A newer generated provider version is now available 🧭\"\n}\n"
        try await Task.detached {
            let handle = try FileHandle(forWritingTo: providerSource)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(readyText.utf8))
        }.value
        let visitBeforeCheck = browser.sessionID
        check.performClick(nil)
        try await waitUntil("The same checked file and its available row appear without refreshing the browser") {
            guard let row = browser.rowsByURL[providerSource], browser.orderingTask == nil else { return false }
            let entry = browser.displayedEntries[row]
            return workspace.preview.state == .previewing && browser.selectedURLs == [providerSource]
                && window.firstResponder === workspace.preview.keyboardFocusTarget
                && (window.firstResponder as? NSTextView)?.string == readyText
                && !entry.isDataless && entry.byteCount == Int64(readyText.utf8.count)
                && browser.sessionID == visitBeforeCheck
        }
        let size = FileSizeText.string(Int64(readyText.utf8.count))
        try require(UIVerification.viewTree(from: workspace.preview.view).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.hasSuffix(" · " + size) }, "Provider Preview retained the old size beside the current file")
        guard finder.isHidden, !workspace.preview.canEditSource(from: browser),
              let editCopy = actionButton("preview-edit-local-copy", in: workspace.preview), !editCopy.isHidden,
              let engine = browser.recoverableFileOperations else {
            throw UIVerification.Failure(message: "Provider readiness must offer only the checked local copy")
        }
        if let evidence {
            try await UIVerification.snapshot(window, to: evidence.appendingPathComponent("preview-provider-available.png"))
        }
        let editors = ApplicationLocalTextEditors.shared
        let output = directory.appendingPathComponent("Generated Provider Copy.json")
        var suggestedDirectory: URL?
        var copyChoices = 0
        editors.previewCopyDestinationForVerification = { _, suggestion in
            copyChoices += 1
            suggestedDirectory = suggestion
            return .init(directory: directory, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        let originalErrorPresenter = browser.operationErrorPresenter
        var copyFailure: String?
        browser.operationErrorPresenter = { copyFailure = $0 }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.operationErrorPresenter = originalErrorPresenter
        }
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === editCopy,
                    "F6 skipped the provider's local copy action")
        workspace.setPreviewEnabled(false)
        browser.focusBrowserContent()
        guard let providerRow = browser.rowsByURL[providerSource] else {
            throw UIVerification.Failure(message: "The resident provider source is missing")
        }
        let providerEntry = browser.displayedEntries[providerRow]
        try require(!providerEntry.isDataless && browser.localOpenTarget(for: providerEntry) == .traverse
            && browser.fileOpeningAppearance(providerEntry).cue == .viewer,
            "The resident provider row advertised original editing")
        try require(NSApp.sendAction(open, to: browser, from: nil), "The resident text Open command was unavailable")
        try await waitUntil("Open shows checked resident cloud text and a local copy action") {
            workspace.preview.state == .previewing && workspace.preview.canEditLocalCopy(from: browser)
        }
        workspace.setPreviewEnabled(false)
        browser.focusBrowserContent()
        let editAction = #selector(BrowserViewController.editTextInTraverse(_:))
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        guard let edit = BrowserMenus.commandItem(editAction, in: fileMenu) else {
            throw UIVerification.Failure(message: "File menu lost the provider's local copy action")
        }
        try require(browser.validateMenuItem(edit) && edit.title == "Edit a Local Copy…"
            && NSApp.sendAction(editAction, to: browser, from: edit), "The file-list command did not prepare the local copy")
        owner.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        try await waitUntil("Preview still opens after a deferred copy request loses its window") {
            workspace.preview.canEditLocalCopy(from: browser)
        }
        try require(copyChoices == 0, "A deferred local copy regained its chooser after focus loss")
        workspace.setPreviewEnabled(false)
        browser.focusBrowserContent()
        try require(browser.validateMenuItem(edit) && edit.title == "Edit a Local Copy…"
            && NSApp.sendAction(editAction, to: browser, from: edit), "The native File command could not start the checked local copy directly")
        try await waitUntil("The provider copy opens through the native Create receipt") {
            if copyFailure != nil || browser.status.stringValue.hasPrefix("Choose a writable folder")
                || browser.status.stringValue.hasPrefix("The source changed") { return true }
            guard let doc = editors.documentForVerification(at: output) else { return false }
            return doc.window.surface.textView.isEditable && doc.window.surface.textView.string == readyText
                && doc.window.window?.isKeyWindow == true && !doc.hasPendingFileWork
        }
        if let copyFailure { throw UIVerification.Failure(message: "The provider copy was refused. \(copyFailure)") }
        try require(copyChoices == 1, "One explicit edit command must open one copy chooser")
        try require(suggestedDirectory?.path == directory.path, "The copy chooser did not suggest the single checked local pane")
        try require(editors.documentForVerification(at: output) != nil,
                    "The provider copy stopped at \(browser.status.stringValue)")
        try await waitUntil("Committed cloud copy appears in the other pane with automatic monitoring off") {
            copyPane.orderingTask == nil && copyPane.rowsByURL[output] != nil
        }
        try require(copyPane.selectedURLs == [source] && workspace.activeBrowser === browser,
                    "Updating the cloud copy destination changed the pane or its selection")
        try require(editors.documentForVerification(at: providerSource) == nil, "The cloud original gained an editor Save target")
        let data = try await Task.detached { [try Data(contentsOf: providerSource), try Data(contentsOf: output)] }.value
        try require(data == [Data(readyText.utf8), Data(readyText.utf8)], "The saved copy or provider original had unexpected bytes")
        editors.documentForVerification(at: output)?.requestClose()
        try await waitUntil("The provider copy editor releases its document") { editors.documentForVerification(at: output) == nil }
        let records = try await engine.inspectExistingHistory().records
        guard let record = records.first(where: { $0.canUndo && $0.locations.contains(output) }) else {
            throw UIVerification.Failure(message: "The provider copy did not record an Undo")
        }
        let coldEngine = RecoverableFileOperations(journalDirectory: history,
            protecting: [editorState], activity: ApplicationFileActivity.beginOperation)
        let undone = await coldEngine.undo(recordID: record.id)
        let originalPreserved = try await Task.detached { try Data(contentsOf: providerSource) == Data(readyText.utf8) }.value
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && originalPreserved, "Local copy Undo did not preserve the original")
        try require(workspace.closeLastTab(in: copyPane), "Could not close the generated copy destination pane")
        window.makeKeyAndOrderFront(nil)
        try await showStaleProviderRow(providerDocument)
        let finderWindow = NSWindow(contentRect: .init(x: window.frame.minX, y: window.frame.minY, width: 240, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        finderWindow.title = "Generated Finder handoff"
        finderWindow.isReleasedWhenClosed = false
        defer { finderWindow.close() }
        var finderReveals: [[URL]] = []
        browser.finderRevealForVerification = {
            finderReveals.append($0)
            finderWindow.makeKeyAndOrderFront(nil)
        }
        defer { browser.finderRevealForVerification = nil }
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === check,
                    "F6 did not reach Check Availability for the provider document")
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === finder,
                    "F6 did not reach the provider document's Finder action")
        finder.performClick(nil)
        try require(finderReveals == [[providerDocument]] && finderWindow.isKeyWindow
            && workspace.preview.state == .metadataOnly, "Reveal must hand off the exact file and wait for the original window to return")
        window.makeKeyAndOrderFront(nil)
        try await waitUntil("Returning from Finder readies the provider document without another action") {
            workspace.preview.state == .previewing && workspace.preview.renderedRasterSize == NSSize(width: 96, height: 64)
                && workspace.preview.renderedURL == nil && browser.selectedURLs == [providerDocument]
                && window.firstResponder === workspace.preview.keyboardFocusTarget
        }
        if let evidence {
            try await UIVerification.snapshot(window, to: evidence.appendingPathComponent("preview-provider-document.png"))
        }
        try await showStaleProviderRow(providerDocument)
        finder.performClick(nil)
        try require(finderReveals == [[providerDocument], [providerDocument]] && finderWindow.isKeyWindow,
                    "The generated provider handoff did not leave the original window")
        workspace.setPreviewEnabled(false)
        window.makeKeyAndOrderFront(nil)
        try await waitUntil("An abandoned Finder handoff leaves Preview closed") {
            workspace.preview.state == .disabled && workspace.preview.hasReleasedSession
        }
        workspace.setPreviewEnabled(true)

        try await showStaleProviderRow(providerDocument)
        browser.tabs[browser.activeIndex].onlyOnlineItems = true
        browser.requestOrdering()
        try await waitUntil("The provider document is selected in the online-only filter") {
            browser.orderingTask == nil && browser.selectedURLs == [providerDocument] && !check.isHidden
        }
        try require(window.makeFirstResponder(check), "Could not focus the filtered file's Check Availability action")
        let filteredVisit = browser.sessionID
        check.performClick(nil)
        try await waitUntil("The available file leaves the online-only results and returns focus to the list") {
            !browser.isLoading && browser.orderingTask == nil && browser.sessionID == filteredVisit
                && browser.showsOnlyOnlineItems && browser.rowsByURL[providerDocument] == nil
                && browser.selectedURLs.isEmpty && workspace.preview.state == .empty
                && window.firstResponder === browser.activeFileView
        }
        browser.tabs[browser.activeIndex].onlyOnlineItems = false
        browser.requestOrdering()
        try await waitUntil("The ready document is available in the full listing") {
            browser.orderingTask == nil && browser.rowsByURL[providerDocument].map { !browser.displayedEntries[$0].isDataless } == true
        }

        for file in [source, nativeDocument, icon] {
            browser.navigate(to: .directory(file.deletingLastPathComponent()))
            try await waitUntil("Generated Preview keyboard item is listed") { !browser.isLoading && browser.rowsByURL[file] != nil }
            browser.setFileSelection([file]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Show Download Options") == nil,
                "An already available file offered Download Options")
            try await waitUntil("Selected \(file.pathExtension) Preview is ready for native keyboard focus") {
                workspace.preview.keyboardFocusTarget != nil && window.firstResponder === browser.activeFileView
                    && (file != nativeDocument || workspace.preview.renderedURL == nativeDocument)
            }
            try require(window.performKeyEquivalent(with: next) && browser.inlinePreviewOwnsFocus
                && window.firstResponder === workspace.preview.keyboardFocusTarget && browser.selectedURLs == [file],
                "F6 did not focus the visible Preview control and preserve the selected row")
            let menu = NSMenu()
            let duplicate = BrowserMenus.item("Duplicate", #selector(BrowserViewController.duplicateSelection(_:)), key: "d", target: browser)
            menu.addItem(duplicate)
            BrowserShortcutMenus.refresh(menu, browser: browser)
            try require(duplicate.keyEquivalent.isEmpty && !browser.validateMenuItem(duplicate),
                "A file operation still competed with native Preview keyboard focus")
            let editCommand = BrowserMenus.item("Edit in Traverse", #selector(BrowserViewController.editTextInTraverse(_:)), target: browser)
            try require(browser.validateMenuItem(editCommand) == (file == source),
                "The editor command must stay bound to the source shown in Preview")
            try require(window.performKeyEquivalent(with: previous) && window.firstResponder === browser.activeFileView
                && browser.selectedURLs == [file], "Shift-F6 did not return to the selected file")
            if file == source {
                guard let edit = actionButton("preview-edit-source", in: workspace.preview), !edit.isHidden,
                      edit.isEnabled else { throw UIVerification.Failure(message: "The checked source did not offer Edit in Traverse") }
                let sourceControl = workspace.preview.keyboardFocusTarget
                try require(window.performKeyEquivalent(with: next) && window.firstResponder === sourceControl,
                    "F6 could not return to the source text")
                try require(window.performKeyEquivalent(with: next) && window.firstResponder === edit,
                    "F6 skipped the visible Edit in Traverse action")
                try require(window.performKeyEquivalent(with: previous) && window.firstResponder === sourceControl
                    && window.performKeyEquivalent(with: next) && window.firstResponder === edit,
                    "Edit in Traverse did not share the source Preview's focus cycle")
                edit.performClick(nil)
                let editors = ApplicationLocalTextEditors.shared
                try await waitUntil("Preview opens its checked local document") {
                    guard let document = editors.documentForVerification(at: file) else { return false }
                    return document.window.window?.isKeyWindow == true && !document.hasPendingFileWork
                        && document.window.surface.textView.isEditable
                        && document.window.surface.textView.string == sourceText
                }
                editors.documentForVerification(at: file)?.requestClose()
                try await waitUntil("The editor's native close retires the checked document") { editors.documentForVerification(at: file) == nil }
                window.makeKeyAndOrderFront(nil)
                try require(browser.selectedURLs == [file] && workspace.preview.isEnabled,
                    "Opening the checked source changed the Preview selection")
                browser.focusBrowserContent()
                try require(window.performKeyEquivalent(with: next) && browser.inlinePreviewOwnsFocus,
                    "F6 did not return to Preview before Refresh")
                browser.refresh(nil)
                try require(workspace.preview.state == .preparing && workspace.preview.contextNameForVerification == file.lastPathComponent
                    && workspace.preview.renderedURL == nil && !workspace.preview.canEditSource(from: browser)
                    && browser.inlinePreviewOwnsFocus && browser.selectedURLs == [file],
                    "Refresh did not retain the selected Preview context while retiring its old edit action")
                try await waitUntil("The refreshed listing prepares only its previously selected source") {
                    guard let field = workspace.preview.keyboardFocusTarget as? NSTextView else { return false }
                    return !browser.isLoading && field.string == sourceText && window.firstResponder === field
                        && workspace.preview.canEditSource(from: browser) && browser.selectedURLs == [file]
                }
                try require(window.performKeyEquivalent(with: previous) && window.firstResponder === browser.activeFileView,
                    "Refresh changed the Preview keyboard focus order")
                browser.refresh(nil)
                let nextFolder = providerDocument.deletingLastPathComponent()
                browser.navigate(to: .directory(nextFolder))
                try await waitUntil("Changing folders retires the pending Preview refresh") {
                    browser.location == .directory(nextFolder) && !browser.isLoading && browser.orderingTask == nil
                        && workspace.preview.state == .empty && workspace.preview.hasReleasedSession
                }
            }
        }
        try require(window.performKeyEquivalent(with: next) && browser.inlinePreviewOwnsFocus, "Second Preview focus failed")
        workspace.togglePreview(nil)
        try require(!workspace.preview.isEnabled && window.firstResponder === browser.activeFileView
            && browser.selectedURLs == [icon], "Hiding focused Preview did not return to the selected file")

        let partial = browser.incompleteListingAction
        let retained = browser.displayedEntries.map(\.url)
        browser.loadError = LocalStorageError.unavailable.userMessage
        browser.refreshStatus()
        try require(browser.overlay.isHidden && !partial.isHidden && partial.title == "Retry Listing"
            && browser.status.stringValue.hasPrefix("Incomplete listing") && browser.displayedEntries.map(\.url) == retained,
            "Partial listing hid its rows or omitted Retry Listing")
        for _ in 0..<12 where window.firstResponder !== partial { _ = window.performKeyEquivalent(with: next) }
        try require(window.firstResponder === partial, "F6 skipped the partial listing recovery control")
        let partialVisit = browser.sessionID
        partial.performClick(nil)
        try await waitUntil("Partial retry retains the visit, selection and content focus") {
            browser.sessionID != partialVisit && !browser.isLoading && browser.orderingTask == nil && partial.isHidden
                && browser.selectedURLs == [icon] && browser.displayedEntries.map(\.url) == retained
                && window.firstResponder === browser.activeFileView
        }

        func showOnlineFolder() {
            browser.rawEntries = []
            browser.displayedEntries = []
            browser.rowsByURL = [:]
            browser.renderFilePresentation(selection: [])
            browser.accessDiagnostic = FolderAccessDiagnostic.describe(LocalStorageError.onlineOnly)
            browser.loadError = LocalStorageError.onlineOnly.userMessage
            browser.refreshStatus()
        }
        showOnlineFolder()
        let actions = browser.overlayActions.arrangedSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        guard actions.count == 2, let retry = actions.first, let openFinder = actions.last else {
            throw UIVerification.Failure(message: "Online-folder recovery controls are missing")
        }
        try require(retry.title == "Retry" && openFinder.title == "Open in Finder" && window.firstResponder === retry,
            "The failed listing did not move browser focus to Retry")
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === openFinder,
            "F6 skipped Open in Finder on the online-folder overlay")
        try require(window.performKeyEquivalent(with: previous) && window.firstResponder === retry,
            "Shift-F6 skipped Retry on the online-folder overlay")
        retry.performClick(nil)
        try await waitUntil("Retry reloads the generated folder and restores file-list focus") {
            !browser.isLoading && browser.rowsByURL[icon] != nil && browser.overlayActions.isHidden
                && window.firstResponder === browser.activeFileView
        }

        var handoffs: [URL] = []
        browser.finderOpenFolderForVerification = { url in
            handoffs.append(url)
            finderWindow.makeKeyAndOrderFront(nil)
            return true
        }
        defer { browser.finderOpenFolderForVerification = nil }
        let folder = icon.deletingLastPathComponent()
        browser.setFileSelection([icon])
        browser.accessDiagnostic = FolderAccessDiagnostic.describe(LocalStorageError.onlineOnly)
        browser.loadError = LocalStorageError.onlineOnly.userMessage
        browser.refreshStatus()
        let onlinePartial = browser.sessionID
        try require(!partial.isHidden && partial.title == "Open in Finder", "Online partial listing did not expose its Finder action")
        try require(browser.selectedURLs == [icon], "Updating the incomplete folder status changed its selection")
        try require(window.makeFirstResponder(partial), "Could not focus the partial-listing Finder action")
        partial.performClick(nil)
        try require(handoffs == [folder] && finderWindow.isKeyWindow && browser.sessionID == onlinePartial,
            "Online listing handoff opened a different folder or cleared visible rows")
        window.makeKeyAndOrderFront(nil)
        try await waitUntil("Returning from Finder completes the partial listing and restores selection") {
            browser.sessionID != onlinePartial && !browser.isLoading && browser.orderingTask == nil && partial.isHidden
                && browser.selectedURLs == [icon] && window.firstResponder === browser.activeFileView
        }
        handoffs.removeAll()
        showOnlineFolder()
        let blockedVisit = browser.sessionID
        try require(window.performKeyEquivalent(with: next) && window.firstResponder === openFinder,
            "The online folder's Finder action lost keyboard focus")
        openFinder.performClick(nil)
        try require(handoffs == [folder] && finderWindow.isKeyWindow && browser.sessionID == blockedVisit,
            "The Finder handoff must capture just this folder and wait for the user to return")
        window.makeKeyAndOrderFront(nil)
        try await waitUntil("Returning from Finder reloads the same folder once and restores content focus") {
            browser.sessionID != blockedVisit && browser.location == .directory(folder) && !browser.isLoading
                && browser.rowsByURL[icon] != nil && window.firstResponder === browser.activeFileView
        }

        showOnlineFolder()
        let finderOpener = browser.finderOpenFolderForVerification
        browser.finderOpenFolderForVerification = { _ in false }
        openFinder.performClick(nil)
        try require(browser.overlayDetail.stringValue.contains("Finder couldn’t open") && window.isKeyWindow,
            "A declined Finder action did not explain the failure")
        browser.finderOpenFolderForVerification = finderOpener
        openFinder.performClick(nil)
        try require(handoffs == [folder, folder] && finderWindow.isKeyWindow,
            "The second handoff did not leave the original folder")
        let nextFolder = providerDocument.deletingLastPathComponent()
        browser.navigate(to: .directory(nextFolder))
        try await waitUntil("The new generated folder settles while Finder is foregrounded") {
            !browser.isLoading && browser.rowsByURL[providerDocument] != nil
        }
        let nextVisit = browser.sessionID
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(60))
        try require(browser.sessionID == nextVisit && browser.location == .directory(nextFolder),
            "Returning to a different folder revived the earlier handoff")
    }

    private static func actionButton(_ identifier: String, in preview: BrowserInlinePreviewController) -> NSButton? {
        UIVerification.viewTree(from: preview.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityIdentifier() == identifier }
    }

    private static func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try require(condition(), message)
    }
    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw UIVerification.Failure(message: message) }
    }
}
#endif
