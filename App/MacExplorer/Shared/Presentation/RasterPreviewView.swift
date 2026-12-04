import AppKit
@_spi(ApplicationOwnership) import ArchiveStorage
@_spi(ApplicationOwnership) import LocalStorage

/// Presentation only: a caller supplies an already-decoded, bounded image.
/// Fit, native pinch magnification and scrolling never read a file or decode
/// another frame. Percentages describe this preview, not original-file pixels.
@MainActor final class RasterPreviewView: NSView {
    private let scroll = NSScrollView()
    private let picture = NSImageView()
    private let scale = NSTextField(labelWithString: "")
    private let zoomOutButton = NSButton(title: "−", target: nil, action: nil)
    private let zoomInButton = NSButton(title: "+", target: nil, action: nil)
    private let fitButton = NSButton(title: "Fit", target: nil, action: nil)
    private var buttons: [NSButton] { [zoomOutButton, zoomInButton, fitButton] }
    private var fitting = false
    private(set) var fitsWindow = true

    var image: NSImage? {
        get { picture.image }
        set {
            picture.image = newValue
            picture.frame = NSRect(origin: .zero, size: newValue?.size ?? .init(width: 1, height: 1))
            buttons.forEach { $0.isEnabled = newValue != nil }
            fitsWindow = true
            needsLayout = true
            fitImage(nil)
        }
    }
    var magnification: CGFloat { scroll.magnification }
    var keyboardFocusTarget: NSView? { fitButton.isEnabled ? fitButton : nil }
    func setImageAccessibilityLabel(_ label: String) { picture.setAccessibilityLabel(label) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self),
           handleZoomKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func handleZoomKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if image != nil, !isHiddenOrHasHiddenAncestor, modifiers == .command || modifiers == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "+", "=": zoomIn(); return true
            case "-": zoomOut(); return true
            case "0": fitImage(nil); return true
            default: break
            }
        }
        return false
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let clip = CenteredRasterClipView()
        clip.drawsBackground = false
        clip.clipsToBounds = true
        clip.postsBoundsChangedNotifications = true
        scroll.contentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 8
        picture.imageScaling = .scaleNone
        picture.imageAlignment = .alignCenter
        picture.setAccessibilityLabel("Image preview")
        scroll.documentView = picture

        zoomOutButton.action = #selector(zoomOut(_:))
        zoomInButton.action = #selector(zoomIn(_:))
        fitButton.action = #selector(fitImage(_:))
        for (button, title, identifier) in [
            (zoomOutButton, "Zoom Out", "raster-preview-zoom-out"),
            (zoomInButton, "Zoom In", "raster-preview-zoom-in"),
            (fitButton, "Fit Image", "raster-preview-fit"),
        ] {
            button.target = self
            button.setAccessibilityLabel(title)
            button.setAccessibilityIdentifier(identifier)
            button.toolTip = title
            button.isEnabled = false
            InterfaceMetrics.setFont(button, base: .systemFont(ofSize: 12))
        }
        fitButton.toolTip = "Fit the preview to the available space. Pinch on a trackpad to zoom."
        InterfaceMetrics.setFont(scale, base: .systemFont(ofSize: 11))
        scale.textColor = .secondaryLabelColor
        scale.toolTip = "Scale relative to the decoded preview. Large images may use a reduced preview."
        let bar = NSStackView(views: [NSView(), scale, zoomOutButton, zoomInButton, fitButton])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 8
        bar.setHuggingPriority(.required, for: .vertical)
        for view in [scroll, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -6),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(magnificationBegan),
            name: NSScrollView.willStartLiveMagnifyNotification, object: scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(updateScale),
            name: NSView.boundsDidChangeNotification, object: clip)
    }
    required init?(coder: NSCoder) { nil }
    deinit { NotificationCenter.default.removeObserver(self) }

    override func layout() {
        super.layout()
        if fitsWindow { fitImage(nil) }
    }

    @objc func fitImage(_ sender: Any?) {
        fitsWindow = true
        guard !fitting, let image, image.size.width > 0, image.size.height > 0 else {
            updateScale(); return
        }
        let viewport = scroll.contentView.frame.size
        guard viewport.width > 0, viewport.height > 0 else { return }
        fitting = true
        defer { fitting = false }
        // A fitted image cannot scroll. Remove legacy scroller gutters before
        // measuring, rather than fitting to the smaller zoomed viewport and
        // then changing the available area when auto-hidden scrollers vanish.
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.tile()
        let available = scroll.contentView.frame.size
        let amount = min(available.width / image.size.width, available.height / image.size.height)
        scroll.setMagnification(max(scroll.minMagnification, min(scroll.maxMagnification, amount)),
            centeredAt: NSPoint(x: picture.frame.midX, y: picture.frame.midY))
        updateScale()
    }

    @objc func zoomIn(_ sender: Any? = nil) { zoom(by: 1.25) }
    @objc func zoomOut(_ sender: Any? = nil) { zoom(by: 0.8) }

    private func zoom(by factor: CGFloat) {
        guard image != nil else { return }
        fitsWindow = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.tile()
        let visible = scroll.contentView.bounds
        scroll.setMagnification(max(scroll.minMagnification, min(scroll.maxMagnification,
            scroll.magnification * factor)), centeredAt: NSPoint(x: visible.midX, y: visible.midY))
        updateScale()
    }
    @objc private func magnificationBegan() {
        fitsWindow = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        updateScale()
    }
    @objc private func updateScale() {
        scale.stringValue = image == nil || fitsWindow ? "" : "\(Int((magnification * 100).rounded()))%"
    }
}

/// A read-only pixel snapshot backed by the same canvas as browser Preview.
@MainActor final class NativeRasterSnapshotWindow: NSWindowController, NSWindowDelegate {
    private let canvas = RasterPreviewView()
    private let caption = NSTextField(labelWithString: "")
    private let pages = NSStackView()
    private let pageLabel = NSTextField(labelWithString: "")
    private let previous = NSButton(title: "Previous Page", target: nil, action: nil)
    private let next = NSButton(title: "Next Page", target: nil, action: nil)
    private var pdf: RasterPDFSnapshot?
    private var page = 1
    private var revision = UUID()
    private var drawing: Task<Void, Never>?
    private var captionText = ""
    var onClose: (() -> Void)?

    init(settings: BrowserSettings, relativeTo parent: NSWindow) {
        let host = NSViewController()
        host.view = NSView()
        let window = ToolWindowChrome.makeWindow(title: "Preview", size: .init(width: 720, height: 520),
            minimumSize: .init(width: 420, height: 300), content: host)
        super.init(window: window)
        caption.lineBreakMode = .byTruncatingTail
        caption.textColor = .secondaryLabelColor
        InterfaceMetrics.setFont(caption, base: .systemFont(ofSize: 12))
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previous.action = #selector(previousPage)
        next.action = #selector(nextPage)
        previous.keyEquivalent = "["
        next.keyEquivalent = "]"
        for (button, symbol) in [(previous, "chevron.left"), (next, "chevron.right")] {
            button.target = self
            button.bezelStyle = .recessed
            button.setAccessibilityLabel(button.title)
            button.toolTip = button.title
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.keyEquivalentModifierMask = .command
        }
        pageLabel.textColor = .secondaryLabelColor
        InterfaceMetrics.setFont(pageLabel, base: .systemFont(ofSize: 12))
        for view in [previous, pageLabel, next] { pages.addArrangedSubview(view) }
        pages.alignment = .centerY
        pages.spacing = 4
        pages.isHidden = true
        let heading = NSStackView(views: [caption, pages])
        heading.alignment = .centerY
        heading.spacing = 8
        let body = NSStackView(views: [heading, canvas])
        body.orientation = .vertical
        body.alignment = .leading
        canvas.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        heading.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        body.spacing = 10
        body.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: host.view.leadingAnchor, constant: 16),
            body.trailingAnchor.constraint(equalTo: host.view.trailingAnchor, constant: -16),
            body.topAnchor.constraint(equalTo: host.view.topAnchor, constant: 12),
            body.bottomAnchor.constraint(equalTo: host.view.bottomAnchor, constant: -12),
        ])
        ToolWindowChrome.install(in: window, settings: settings)
        ToolWindowChrome.position(window, relativeTo: parent)
        window.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func present(_ image: CGImage, title: String, caption message: String, pdf: RasterPDFSnapshot? = nil, visible: Bool = true) {
        drawing?.cancel()
        revision = UUID()
        self.pdf = pdf
        page = 1
        window?.title = title
        captionText = message
        caption.stringValue = message
        caption.toolTip = message
        canvas.setImageAccessibilityLabel(title)
        canvas.image = NSImage(cgImage: image, size: .zero)
        updatePageControls()
        window?.initialFirstResponder = canvas.keyboardFocusTarget
        if visible {
            showWindow(nil)
            window?.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func previousPage() { showPage(page - 1) }
    @objc private func nextPage() { showPage(page + 1) }

    private func showPage(_ number: Int) {
        guard let pdf, drawing == nil, (1...pdf.pageCount).contains(number) else { return }
        let request = revision
        drawing = Task { @MainActor [weak self] in
            defer {
                self?.drawing = nil
                self?.updatePageControls()
            }
            do {
                let rendered = try await pdf.renderPage(number)
                guard let self, request == revision, !Task.isCancelled else { return }
                page = number
                canvas.image = NSImage(cgImage: rendered.image, size: .zero)
                caption.stringValue = captionText
            } catch {
                guard let self, request == revision, !Task.isCancelled else { return }
                caption.stringValue = "That page couldn’t be displayed."
            }
        }
        updatePageControls()
    }

    private func updatePageControls() {
        pages.isHidden = pdf == nil
        previous.isEnabled = drawing == nil && page > 1
        next.isEnabled = drawing == nil && page < (pdf?.pageCount ?? 1)
        if let pdf { pageLabel.stringValue = "Page \(page.formatted()) of \(pdf.pageCount.formatted())" }
    }

    func closeAndDrain() async {
        let pending = drawing
        close()
        await pending?.value
    }

    #if DEBUG
    var verifiedRasterWindow: NSWindow? { canvas.image == nil ? nil : window }
    #endif

    func windowWillClose(_ notification: Notification) {
        revision = UUID()
        drawing?.cancel()
        pdf = nil
        canvas.image = nil
        onClose?()
    }
}

/// Keep a small or zoomed-out document centred without allowing its paint to
/// escape the native clip view into the tool's controls or footer.
@MainActor private final class CenteredRasterClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return bounds }
        if document.frame.width < bounds.width {
            bounds.origin.x = document.frame.midX - bounds.width / 2
        }
        if document.frame.height < bounds.height {
            bounds.origin.y = document.frame.midY - bounds.height / 2
        }
        return bounds
    }
}
