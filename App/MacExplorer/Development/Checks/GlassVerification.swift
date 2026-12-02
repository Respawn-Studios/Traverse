import AppKit

#if DEBUG
import ScreenCaptureKit

/// App-owned generated pixels only. The integrating runner owns launch and capture.
@MainActor
enum GlassVerification {
    struct Failure: Error { let message: String }

    /// Structural checks can go red independently of a WindowServer screenshot.
    /// They do not establish that the material visibly transmits background color.
    static func inspectBrowser(_ browser: BrowserViewController, output: URL) throws -> [String: Any] {
        browser.view.window?.contentView?.layoutSubtreeIfNeeded()
        let surface = browser.navigationSurface
        let content = surface?.contentView
        let material = surface.flatMap { surface in
            nativeGlass(in: surface) ?? surface.subviews.first { $0 !== content }
        }
        let bounds = surface?.bounds ?? .zero
        let materialBounds = material.map { surface!.convert($0.bounds, from: $0) } ?? .zero
        let contentBounds = content.map { surface!.convert($0.bounds, from: $0) } ?? .zero
        func covers(_ rect: NSRect) -> Bool {
            bounds.width > 1 && bounds.height > 1 && abs(rect.minX - bounds.minX) < 1
                && abs(rect.minY - bounds.minY) < 1 && abs(rect.width - bounds.width) < 1
                && abs(rect.height - bounds.height) < 1
        }
        var hasNativeGlass = false
        var correctContent = false
        var style = "fallback"
        if #available(macOS 26.0, *), let glass = material as? NSGlassEffectView, let surface, let content {
            hasNativeGlass = true
            if let layer = surface.subviews.firstIndex(of: glass), let foreground = surface.subviews.firstIndex(of: content) {
                correctContent = glass.contentView == nil && layer < foreground
            }
            style = glass.style == .regular ? "regular" : "clear"
        }
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let expectsNativeGlass: Bool
        if #available(macOS 26.0, *) {
            expectsNativeGlass = BrowserMaterialPolicy.glassEnabled(style: browser.settings.navigationStyle,
                enabled: browser.settings.glassNavigation, reduceTransparency: reduceTransparency, increaseContrast: increaseContrast)
        } else { expectsNativeGlass = false }
        var failures: [String] = []
        if surface == nil { failures.append("Missing navigation surface") }
        if !covers(materialBounds) { failures.append("Material does not cover navigation bounds") }
        if !covers(contentBounds) { failures.append("Content geometry does not cover navigation bounds") }
        if expectsNativeGlass && !hasNativeGlass { failures.append("Glass preference did not install NSGlassEffectView") }
        if expectsNativeGlass && !correctContent { failures.append("Navigation controls are not above the native glass material") }
        if expectsNativeGlass && (browser.tabStrip.drawsSolidBackground || browser.pathContainer.drawsSolidBackground) {
            failures.append("An opaque navigation row fill covers the material")
        }
        if material?.isHiddenOrHasHiddenAncestor == true { failures.append("Material has a hidden ancestor") }
        let report: [String: Any] = [
            "structuralPassed": failures.isEmpty, "failures": failures,
            "runtime": ProcessInfo.processInfo.operatingSystemVersionString,
            "reduceTransparency": reduceTransparency,
            "increaseContrast": increaseContrast,
            "reduceMotion": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            "navigationPreference": browser.settings.navigationStyle.rawValue,
            "materialClass": material.map { String(describing: type(of: $0)) } ?? "missing",
            "nativeGlass": hasNativeGlass, "style": style, "correctContentOwner": correctContent,
            "surfaceBounds": NSStringFromRect(bounds), "materialBounds": NSStringFromRect(materialBounds),
            "contentBounds": NSStringFromRect(contentBounds),
            "tabStripSolidFill": browser.tabStrip.drawsSolidBackground,
            "addressRowSolidFill": browser.pathContainer.drawsSolidBackground,
            "windowIsOpaque": browser.view.window?.isOpaque ?? true,
            "windowIsKey": browser.view.window?.isKeyWindow ?? false,
            "usesWindowBackdrop": surface?.usesWindowBackdrop ?? false,
            "workspaceChrome": browser.workspace?.showsSharedChromeBackdropForVerification == true,
            "captureBoundary": "Structure only; visible transparency requires a capture of the exact app-owned probe window",
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("glass-structure.json"), options: .atomic)
        return report
    }

    static func verifyBrowser(_ browser: BrowserViewController, output: URL) throws {
        let report = try inspectBrowser(browser, output: output)
        guard report["structuralPassed"] as? Bool == true else {
            throw Failure(message: (report["failures"] as? [String] ?? []).joined(separator: "; "))
        }
    }

    static func verifyStatusFooter(_ browser: BrowserViewController, output: URL) async throws {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--qualify-glass"), args.contains("--glass-in-window"), browser.isVerificationSession,
              let workspace = browser.workspace, workspace.activeBrowser === browser, let window = browser.view.window,
              window.isKeyWindow, window.attachedSheet == nil,
              let container = browser.statusContextContainerForVerification else {
            throw Failure(message: "Status footer verification requires the exact foreground Glass workspace")
        }
        let settings = browser.settings
        let originalSize = settings.interfaceSize
        let originalMotion = settings.motion
        let originalAppearance = window.appearance
        let originalFrame = window.frame
        defer {
            browser.renderLocalStatusContextForVerification = nil
            browser.showStatusContext("")
            settings.interfaceSize = originalSize
            settings.motion = originalMotion
            window.appearance = originalAppearance
            window.setFrame(originalFrame, display: true)
            workspace.settleStatusFooter()
        }
        var records: [[String: Any]] = []
        for (scale, appearance) in [(100, NSAppearance.Name.aqua), (150, NSAppearance.Name.darkAqua)] {
            var context = ""
            var action: BrowserViewController.StatusContextAction?
            var progress: BrowserViewController.StatusContextProgress?
            browser.renderLocalStatusContextForVerification = { [weak browser] in
                browser?.showStatusContext(context, action: action, progress: progress)
            }
            window.appearance = NSAppearance(named: appearance)
            settings.interfaceSize = .init(scale)
            settings.motion = .init(mode: .full)
            browser.updateLocalStatusContext()
            workspace.settleStatusFooter()
            window.setContentSize(.init(width: 835, height: 610))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(140))
            let initial = browser.displayedStatusContextHeight
            var actions = 0
            action = browser.currentStatusAction(title: "Stop", description: "Stop the generated upload") { _ in actions += 1 }
            context = "Google Drive · My Drive · Can add files · Uploading the new file"
            progress = .init(completed: 2_097_152, total: 8_388_608)
            browser.updateLocalStatusContext()
            let target = browser.desiredStatusContextHeight
            var samples = [browser.displayedStatusContextHeight]
            for _ in 0..<36 where samples.last != target {
                try await Task.sleep(for: .milliseconds(10))
                samples.append(browser.displayedStatusContextHeight)
            }
            window.contentView?.layoutSubtreeIfNeeded()
            let intermediate = samples.contains { $0 > 0.5 && $0 < target - 0.5 }
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            guard initial == 0, target > 0, abs((samples.last ?? 0) - target) <= 0.5, reduced || intermediate,
                  workspace.footerHeight?.constant == browser.statusFooterHeight(showsOperation: !workspace.operationButton.isHidden) else {
                throw Failure(message: "Status footer at \(scale)% did not settle as expected, initial \(initial), desired \(target), footer \(workspace.footerHeight?.constant ?? -1), text \(browser.statusContext.stringValue), key \(window.isKeyWindow), activeSpace \(window.isOnActiveSpace), motion \(settings.motion.allows(.panes)), systemReduceMotion \(reduced), samples \(samples)")
            }
            let views = [browser.statusContext, browser.statusContextProgress, browser.statusContextButton] as [NSView]
            let rectangles = views.map { container.convert($0.bounds, from: $0) }
            guard views.allSatisfy({ !$0.isHiddenOrHasHiddenAncestor }),
                  rectangles.allSatisfy({ $0.width > 0 && $0.height > 0 && container.bounds.insetBy(dx: -1, dy: -1).contains($0) }),
                  rectangles[0].maxX <= rectangles[1].minX + 0.5,
                  rectangles[1].maxX <= rectangles[2].minX + 0.5,
                  browser.statusContextProgress.doubleValue / browser.statusContextProgress.maxValue == 0.25 else {
                throw Failure(message: "Status footer at \(scale)% clipped or overlapped the controls, row \(container.bounds), controls \(rectangles.map(NSStringFromRect))")
            }
            let image = output.appendingPathComponent("glass-status-\(scale).png")
            _ = try await saveCompositedWindow(window, to: image)
            browser.statusContextButton.performClick(nil)
            action = browser.currentStatusAction(title: "Review…", description: "Review generated Drive activity") { _ in actions += 1 }
            context = "Google Drive · My Drive · Activity needs review"
            progress = nil
            browser.updateLocalStatusContext()
            window.contentView?.layoutSubtreeIfNeeded()
            guard actions == 1, browser.statusContextButton.title == "Review…", browser.statusContextProgress.isHidden,
                  abs(browser.displayedStatusContextHeight - target) <= 0.5,
                  window.makeFirstResponder(browser.statusContextButton) else {
                throw Failure(message: "The context did not replace Stop with its settled Review action")
            }
            settings.motion.mode = .off
            context = ""
            action = nil
            browser.updateLocalStatusContext()
            window.contentView?.layoutSubtreeIfNeeded()
            guard browser.displayedStatusContextHeight == 0, browser.statusContextButton.actionHandler == nil,
                  window.firstResponder === browser.activeFileView else {
                throw Failure(message: "Hiding settled status did not clear its action and return file focus")
            }
            records.append(["interfacePercent": scale, "appearance": appearance.rawValue, "expanded": target,
                "sampledContextHeights": samples, "intermediateMotion": intermediate, "systemReduceMotion": reduced,
                "labelProgressAndButton": rectangles.map(NSStringFromRect), "ownedWindowCapture": image.lastPathComponent])
        }
        try JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("glass-status-footer.json"), options: .withoutOverwriting)
    }

    /// Keep this window retained until capture finishes. Its windowNumber is the
    /// sole permitted capture target; never replace it with a desktop capture.
    static func makeProbeWindow() -> NSWindow {
        let canvas = GlassProbeBackdrop(frame: NSRect(x: 0, y: 0, width: 900, height: 360))
        let regular = NavigationGlassSurface(contentView: probeContent("Regular — native material over generated in-window content"), cornerRadius: 16, usesWindowBackdrop: false)
        regular.frame = NSRect(x: 20, y: 250, width: 860, height: 80)
        regular.autoresizingMask = [.width]
        canvas.addSubview(regular)
        if #available(macOS 26.0, *) {
            let clear = NSGlassEffectView(frame: NSRect(x: 20, y: 140, width: 860, height: 80))
            clear.style = .clear
            clear.cornerRadius = 16
            clear.contentView = probeContent("Clear — diagnostic comparison, not the shipping navigation choice")
            clear.autoresizingMask = [.width]
            canvas.addSubview(clear)
        }
        let solid = GlassProbeOpaque(frame: NSRect(x: 20, y: 30, width: 860, height: 80))
        let solidContent = probeContent("Opaque control — colored bands must disappear here")
        pin(solidContent, inside: solid)
        solid.autoresizingMask = [.width]
        canvas.addSubview(solid)
        let window = NSWindow(contentRect: canvas.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Mac Explorer — generated glass material probe"
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        window.center()
        window.makeKeyAndOrderFront(nil)
        canvas.layoutSubtreeIfNeeded()
        return window
    }

    /// Covers the complete browser frame with generated content behind it. Keep
    /// this retained and below the browser throughout an exact-browser capture.
    /// This makes a behind-window comparison factual without sampling a desktop
    /// or another app. Close it after the capture; do not capture this window as
    /// a substitute for the browser itself.
    static func makeBrowserBackdropWindow(behind browser: NSWindow) -> NSWindow {
        let frame = browser.frame.insetBy(dx: -40, dy: -40)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "Mac Explorer — generated browser backdrop"
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.level = browser.level
        let canvas = GlassProbeBackdrop(frame: NSRect(origin: .zero, size: frame.size))
        canvas.autoresizingMask = [.width, .height]
        window.contentView = canvas
        window.order(.below, relativeTo: browser.windowNumber)
        browser.makeKeyAndOrderFront(nil)
        return window
    }

    /// Keep production Glass and its browser geometry fixed while changing a
    /// neutral stimulus. The in-window probe isolates the material's sampling
    /// from any behind-window blending or multi-window capture behavior.
    @discardableResult static func verifyBrowserBackdrop(_ browser: BrowserViewController, fixture: URL,
        output: URL, inWindow: Bool = false) async throws -> [String: Any] {
        guard browser.isVerificationSession,
              ProcessInfo.processInfo.arguments.contains("--qualify-glass"),
              fixture.isFileURL, fixture.standardizedFileURL == fixture.resolvingSymlinksInPath().standardizedFileURL,
              fixture.deletingLastPathComponent().lastPathComponent == "fixtures",
              fixture.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == ".build",
              browser.location.directoryURL?.standardizedFileURL == fixture.standardizedFileURL,
              browser.tabs.count == 1,
              let window = browser.view.window, NSApplication.shared.windows.contains(where: { $0 === window }),
              let workspace = browser.workspace, workspace.activeBrowser === browser,
              window.contentViewController === workspace, workspace.showsSharedChromeBackdropForVerification,
              let surface = browser.navigationSurface,
              !surface.usesWindowBackdrop, !surface.isUsingOpaqueSurface,
              browser.settings.navigationStyle == .glass,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
              !browser.folderScroll.isHidden, browser.table.numberOfRows > 0 else {
            throw Failure(message: "Browser glass comparison requires the foreground workspace, its shared Glass backdrop, and a loaded generated listing")
        }
        guard #available(macOS 26.0, *) else { throw Failure(message: "Native browser glass comparison requires macOS 26 or later") }
        let marker = fixture.appendingPathComponent(".mac-explorer-fixture.json")
        let markerData = try await Task.detached { try Data(contentsOf: marker) }.value
        let metadata = try JSONSerialization.jsonObject(with: markerData) as? [String: Any]
        let build = fixture.deletingLastPathComponent().deletingLastPathComponent()
        guard metadata?["generator"] as? String == "mac-explorer-dev", metadata?["complete"] as? Bool == true,
              output.standardizedFileURL == output.resolvingSymlinksInPath().standardizedFileURL,
              output.path.hasPrefix(build.appendingPathComponent("evidence").path + "/") else {
            throw Failure(message: "Refused unowned glass comparison input or output")
        }
        if !inWindow { try await verifyBrowserFilterLegibility(browser, window: window, output: output) }
        let selection = browser.table.selectedRowIndexes
        defer { browser.table.selectRowIndexes(selection, byExtendingSelection: false) }
        browser.table.deselectAll(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        let points = browserPoints(browser, surface: surface)
        if inWindow {
            return try await verifyInsideBrowserWindow(window, browser: browser, surface: surface,
                fixture: fixture, output: output, points: points)
        }
        let frame = window.frame
        let initialOpacity = window.isOpaque
        let backdrop = makeBrowserBackdropWindow(behind: window)
        defer { backdrop.close() }
        guard let canvas = backdrop.contentView as? GlassProbeBackdrop else {
            throw Failure(message: "Generated browser backdrop was unavailable")
        }
        let brightnessOffsets: [CGFloat] = [-0.12, 0.12]
        let reference = try await captureBackdropControl(over: backdrop, canvas: canvas, owner: window, offsets: brightnessOffsets)
        var readings: [[String: Any]] = []
        var colors: [(navigation: [[Double]], files: [[Double]], backdrop: [[Double]])] = []
        for brightness in brightnessOffsets {
            try Task.checkCancellation()
            canvas.brightnessOffset = brightness
            canvas.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(450))
            guard NSApplication.shared.isActive, NSApplication.shared.keyWindow === window,
                  window.frame == frame, backdrop.frame.contains(window.frame), window.isVisible,
                  window.attachedSheet == nil, window.isOnActiveSpace, backdrop.isOnActiveSpace,
                  browser.location.directoryURL?.standardizedFileURL == fixture.standardizedFileURL else {
                throw Failure(message: "Browser glass capture lost foreground ownership, fixture location or complete generated backdrop coverage")
            }
            let scene = try await captureOwnedScene(window, over: backdrop, keyOwner: window)
            let width = frame.width + scene.leading + scene.trailing
            let edge = scene.leading > 0 ? -scene.leading / 2 : frame.width + scene.trailing / 2
            let controlPoints = [0.28, 0.49, 0.70].map { NSPoint(x: edge, y: frame.height * $0) }
            let navigation = try sample(scene.bitmap, window: window, points: points.navigation,
                leadingMargin: scene.leading, captureWidth: width)
            let files = try sample(scene.bitmap, window: window, points: points.files,
                leadingMargin: scene.leading, captureWidth: width)
            let control = try sample(scene.bitmap, window: window, points: controlPoints,
                leadingMargin: scene.leading, captureWidth: width)
            readings.append(["backdropBrightnessOffset": brightness,
                             "navigationChannelSpread": channelSpread(navigation), "fileRowChannelSpread": channelSpread(files),
                             "navigationRGBA": navigation, "fileRowRGBA": files, "exposedBackdropRGBA": control,
                             "windowOpaque": window.isOpaque])
            colors.append((navigation, files, control))
        }
        let navigationDeltas = channelDeltas(colors[0].navigation, colors[1].navigation)
        let fileDeltas = channelDeltas(colors[0].files, colors[1].files)
        let backdropDeltas = channelDeltas(colors[0].backdrop, colors[1].backdrop)
        let stimulusConfirmed = backdropDeltas.filter { $0 > 0.10 }.count >= 2
        let opacityPreserved = readings.allSatisfy { $0["windowOpaque"] as? Bool == initialOpacity }
        let referencePassed = reference["transparentPassed"] as? Bool == true && reference["opaquePassed"] as? Bool == true
        let passed = stimulusConfirmed && referencePassed && opacityPreserved && navigationDeltas.filter { $0 > 0.045 }.count >= 2
            && (fileDeltas.max() ?? 1) < 0.035
        let report: [String: Any] = [
            "passed": passed, "mode": "ScreenCaptureKit.currentProcess/two-window-glass-comparison",
            "windowNumber": window.windowNumber, "windowIsOpaque": window.isOpaque,
            "windowBackgroundAlpha": window.backgroundColor.alphaComponent,
            "workspaceChrome": true,
            "reduceTransparency": NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            "increaseContrast": NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            "backdropStimulusConfirmed": stimulusConfirmed, "exposedBackdropDeltas": backdropDeltas,
            "separateTransparentWindowControl": reference,
            "windowOpacityPreservedWithReference": opacityPreserved,
            "navigationPixelDeltas": navigationDeltas, "fileRowPixelDeltas": fileDeltas, "readings": readings,
            "captureBoundary": "The generated browser and a narrow visible edge of its generated backdrop. Only numeric samples are retained.",
        ]
        let reportURL = output.appendingPathComponent("glass-browser-comparison.json")
        let reportData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try await Task.detached { try reportData.write(to: reportURL, options: .atomic) }.value
        guard stimulusConfirmed else { throw Failure(message: "The exposed backdrop did not show the programmed brightness change.") }
        guard referencePassed else { throw Failure(message: "The separate capture control did not distinguish transparent and opaque areas. See glass-browser-comparison.json.") }
        guard passed else { throw Failure(message: "Window composition did not verify glass contrast and stable file rows. See glass-browser-comparison.json.") }
        return report
    }

    private struct BrowserPoints {
        let navigation: [NSPoint]
        let files: [NSPoint]
    }

    private static func browserPoints(_ browser: BrowserViewController, surface: NavigationGlassSurface) -> BrowserPoints {
        let fractions: [CGFloat] = [0.35, 0.45, 0.55, 0.65, 0.78, 0.91]
        // With one tab, these points sit between the tab and the chrome edge.
        let navigation = fractions.map {
            surface.convert(NSPoint(x: surface.bounds.width * $0, y: surface.bounds.maxY - 18), to: nil)
        }
        let visible = browser.table.rows(in: browser.table.visibleRect)
        let row = min(browser.table.numberOfRows - 1, visible.location + (visible.length > 1 ? 1 : 0))
        let rowRect = browser.table.rect(ofRow: row)
        let files = fractions.map {
            browser.table.convert(NSPoint(x: browser.table.visibleRect.minX + browser.table.visibleRect.width * $0,
                                          y: rowRect.minY + 2), to: nil)
        }
        return .init(navigation: navigation, files: files)
    }

    private static func verifyInsideBrowserWindow(_ window: NSWindow, browser: BrowserViewController,
        surface: NavigationGlassSurface, fixture: URL, output: URL, points: BrowserPoints) async throws -> [String: Any] {
        let search = browser.folderFilter.displaysSearch ? browser.metadataSearch.queryField : browser.filterField
        guard let glass = nativeGlass(in: surface), glass.superview === surface,
              surface.bounds.width >= 400, surface.bounds.height >= 28,
              search.window === window, !search.isHiddenOrHasHiddenAncestor, search.isGlassEnabled,
              search.bounds.width >= 80, search.bounds.height >= 12 else {
            throw Failure(message: "The browser navigation does not have the expected native material and geometry.")
        }
        let searchBounds = search.convert(search.bounds, to: nil)
        let searchPoints = [0.36, 0.51, 0.65, 0.79].map { fraction in
            search.convert(NSPoint(x: search.bounds.width * fraction, y: search.bounds.minY + 3), to: nil)
        }
        let bounds = surface.bounds
        let frame = window.frame
        let stimulus = GlassProbeBackdrop(frame: bounds)
        let control = GlassProbeBackdrop(frame: NSRect(x: bounds.maxX - 28, y: bounds.maxY - 26, width: 24, height: 16))
        surface.addSubview(stimulus, positioned: .below, relativeTo: glass)
        surface.addSubview(control, positioned: .above, relativeTo: glass)
        defer { stimulus.removeFromSuperview(); control.removeFromSuperview() }
        let controlPoints = [0.22, 0.52, 0.82].map {
            control.convert(NSPoint(x: control.bounds.width * $0, y: control.bounds.midY), to: nil)
        }
        func requireOwnedScene() throws {
            try Task.checkCancellation()
            guard NSApplication.shared.isActive, NSApplication.shared.keyWindow === window, window.isVisible,
                  window.isOnActiveSpace, window.attachedSheet == nil, window.frame == frame,
                  surface.bounds == bounds, glass.superview === surface, !surface.isUsingOpaqueSurface,
                  search.isGlassEnabled, !search.isHiddenOrHasHiddenAncestor, search.convert(search.bounds, to: nil) == searchBounds,
                  browser.location.directoryURL?.standardizedFileURL == fixture.standardizedFileURL else {
                throw Failure(message: "Same-window Glass capture lost its generated scene, layout or focus.")
            }
        }
        var frames: [(navigation: [[Double]], search: [[Double]], files: [[Double]], control: [[Double]])] = []
        let offsets: [CGFloat] = [-0.12, 0.12]
        for (index, offset) in offsets.enumerated() {
            try requireOwnedScene()
            stimulus.brightnessOffset = offset
            control.brightnessOffset = offset
            stimulus.displayIfNeeded()
            control.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(450))
            try requireOwnedScene()
            let image = output.appendingPathComponent("glass-in-window-\(index).png")
            let data = try await saveCompositedWindow(window, to: image)
            try requireOwnedScene()
            guard let bitmap = NSBitmapImageRep(data: data) else {
                throw Failure(message: "The same-window capture could not be read.")
            }
            frames.append((try sample(bitmap, window: window, points: points.navigation),
                try sample(bitmap, window: window, points: searchPoints),
                try sample(bitmap, window: window, points: points.files),
                try sample(bitmap, window: window, points: controlPoints)))
        }
        let navigation = channelDeltas(frames[0].navigation, frames[1].navigation)
        let searchDeltas = channelDeltas(frames[0].search, frames[1].search)
        let files = channelDeltas(frames[0].files, frames[1].files)
        let controlDeltas = channelDeltas(frames[0].control, frames[1].control)
        let stimulusVisible = controlDeltas.filter { $0 > 0.10 }.count >= 2
        let searchResponded = searchDeltas.filter { $0 > 0.03 }.count >= 2
        let passed = stimulusVisible && navigation.filter { $0 > 0.045 }.count >= 2 && searchResponded && (files.max() ?? 1) < 0.035
        let report: [String: Any] = ["passed": passed, "mode": "generated-browser-same-window-glass",
            "navigationDeltas": navigation, "searchDeltas": searchDeltas, "fileRowDeltas": files, "controlDeltas": controlDeltas,
            "searchMode": browser.folderFilter.displaysSearch ? "query" : "loaded-filename-filter", "searchResponded": searchResponded,
            "stimulusVisible": stimulusVisible, "windowOpaque": window.isOpaque,
            "captureBoundary": "One generated app window. The stimulus is drawn inside the window."]
        let reportData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        let receipt = output.appendingPathComponent("glass-in-window.json")
        try await Task.detached { try reportData.write(to: receipt, options: .atomic) }.value
        guard passed else { throw Failure(message: "Same-window capture did not verify responsive Glass for navigation and Search with stable file rows. See glass-in-window.json.") }
        return report
    }

    private static func saveCompositedWindow(_ window: NSWindow, to url: URL) async throws -> Data {
        let data = try await NativeMotionRecorder.compositedOwnedWindowPNG(window)
        try await Task.detached { try data.write(to: url, options: .withoutOverwriting) }.value
        return data
    }

    /// Sample three neighboring regions of an independent clear host. An
    /// unpainted band tests transmission by the capture; a separate band
    /// tests AppKit's standard behind-window material with no browser layers.
    private static func captureBackdropControl(over backdrop: NSWindow, canvas: GlassProbeBackdrop,
                                               owner: NSWindow, offsets: [CGFloat]) async throws -> [String: Any] {
        let size = NSSize(width: 400, height: 180)
        let frame = NSRect(x: owner.frame.midX - size.width / 2, y: owner.frame.midY - size.height / 2,
                           width: size.width, height: size.height)
        let front = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        front.title = "Mac Explorer — generated transparent window control"
        front.isReleasedWhenClosed = false
        front.ignoresMouseEvents = true
        front.hasShadow = false
        front.backgroundColor = .clear
        front.isOpaque = false
        front.level = owner.level
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        front.contentView = root
        let material = NSVisualEffectView(frame: .init(x: 0, y: 60, width: size.width, height: 60))
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .active
        root.addSubview(material)
        root.addSubview(GlassProbeOpaque(frame: .init(x: 0, y: 0, width: size.width, height: 60)))
        // Place the known stimulus immediately under the clear host, with the
        // actual browser remaining key. Restore the order before its capture.
        backdrop.order(.above, relativeTo: owner.windowNumber)
        front.order(.above, relativeTo: backdrop.windowNumber)
        defer {
            front.close()
            backdrop.order(.below, relativeTo: owner.windowNumber)
        }
        let points = [150.0, 90.0, 30.0].flatMap { y in
            [0.25, 0.5, 0.75].map { NSPoint(x: size.width * $0, y: y) }
        }
        var pixels: [[[Double]]] = []
        for brightness in offsets {
            canvas.brightnessOffset = brightness
            canvas.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(450))
            guard !front.isOpaque, front.backgroundColor.alphaComponent == 0 else {
                throw Failure(message: "The generated transparent control lost its clear window background.")
            }
            let scene = try await captureOwnedScene(front, over: backdrop, keyOwner: owner)
            pixels.append(try sample(scene.bitmap, window: front, points: points, leadingMargin: scene.leading,
                captureWidth: size.width + scene.leading + scene.trailing))
        }
        let deltas = channelDeltas(pixels[0], pixels[1])
        return ["transparentDeltas": Array(deltas[0..<3]), "standardMaterialDeltas": Array(deltas[3..<6]),
                "opaqueDeltas": Array(deltas[6..<9]), "transparentPassed": deltas[0..<3].filter { $0 > 0.10 }.count >= 2,
                "standardMaterialResponded": deltas[3..<6].filter { $0 > 0.045 }.count >= 2,
                "opaquePassed": (deltas[6..<9].max() ?? 1) < 0.035]
    }

    private static func captureOwnedScene(_ frontWindow: NSWindow, over backdrop: NSWindow, keyOwner: NSWindow) async throws
        -> (bitmap: NSBitmapImageRep, leading: CGFloat, trailing: CGFloat) {
        let frame = frontWindow.frame
        let behindFrame = backdrop.frame
        func sceneIsCurrent() -> Bool {
            NSApp.isActive && NSApp.keyWindow === keyOwner && keyOwner.attachedSheet == nil
                && frontWindow.frame == frame && backdrop.frame == behindFrame
                && frontWindow.isVisible && frontWindow.isOnActiveSpace && backdrop.isOnActiveSpace
        }
        guard let frontID = CGWindowID(exactly: frontWindow.windowNumber), frontID > 0,
              let backdropID = CGWindowID(exactly: backdrop.windowNumber), backdropID > 0,
              NSApp.windows.contains(where: { $0 === frontWindow }), NSApp.windows.contains(where: { $0 === backdrop }) else {
            throw Failure(message: "The generated capture windows were unavailable.")
        }
        let content = try await SCShareableContent.currentProcess
        try Task.checkCancellation()
        guard sceneIsCurrent(), let front = content.windows.first(where: { $0.windowID == frontID && $0.isOnScreen }),
              let under = content.windows.first(where: { $0.windowID == backdropID && $0.isOnScreen }),
              abs(front.frame.width - frame.width) <= 1, abs(front.frame.height - frame.height) <= 1 else {
            throw Failure(message: "Generated browser capture geometry or focus changed.")
        }
        let scene = try NativeMotionRecorder.ownedSceneFilter(window: front, over: under, displays: content.displays, backdropMargin: 16)
        let scale = CGFloat(scene.filter.pointPixelScale)
        let width = (scene.crop.width * scale).rounded(), height = (scene.crop.height * scale).rounded()
        guard scale > 0, width > 0, height > 0, width * height <= 8_000_000 else {
            throw Failure(message: "The generated browser crop exceeds the capture size limit.")
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = scene.crop
        configuration.width = Int(width)
        configuration.height = Int(height)
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsDisplay = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: scene.filter, configuration: configuration)
        try Task.checkCancellation()
        guard sceneIsCurrent(), image.width == configuration.width, image.height == configuration.height else {
            throw Failure(message: "Generated browser capture no longer matched the admitted crop.")
        }
        return (NSBitmapImageRep(cgImage: image), scene.leadingMargin, scene.trailingMargin)
    }

    private static func channelDeltas(_ first: [[Double]], _ second: [[Double]]) -> [Double] {
        zip(first, second).map { left, right in
            zip(left.prefix(3), right.prefix(3)).map { abs($0.0 - $0.1) }.max() ?? 0
        }
    }

    /// Measure visible control glyphs separately from external backdrop transmission.
    private static func verifyBrowserFilterLegibility(_ browser: BrowserViewController, window: NSWindow, output: URL) async throws {
        let settings = browser.settings
        let savedAppearance = settings.appearance
        let savedSearchScope = settings.defaultSearchScope
        let appAppearance = NSApplication.shared.appearance
        defer {
            settings.appearance = savedAppearance
            NSApplication.shared.appearance = appAppearance
            settings.defaultSearchScope = savedSearchScope
            browser.folderFilter.resetDefaultAfterNavigation()
            browser.folderFilter.synchronize()
        }
        settings.defaultSearchScope = .filter
        browser.folderFilter.resetDefaultAfterNavigation()
        browser.folderFilter.synchronize()
        browser.focusBrowserContent()

        let field = browser.filterField
        var readings: [[String: Any]] = []
        for (appearance, name) in [(BrowserAppearance.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            let file = output.appendingPathComponent("glass-browser-filter-\(appearance.rawValue).png")
            settings.appearance = appearance
            BrowserAppearanceController.apply(appearance)
            try await UIVerification.waitUntil("Visible Glass filter theme update") {
                field.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name
            }
            try await Task.sleep(for: .milliseconds(350))
            window.contentView?.layoutSubtreeIfNeeded()
            guard window.isKeyWindow, field.isEnabled, field.window === window,
                  !field.isHiddenOrHasHiddenAncestor, field.placeholderString == "Filter loaded filenames",
                  field.stringValue.isEmpty, let cell = field.cell as? NSSearchFieldCell else {
                throw Failure(message: "The generated Glass filter is unavailable for visible contrast measurement")
            }
            let frame = window.frame
            let text = cell.searchTextRect(forBounds: field.bounds).insetBy(dx: 2, dy: 1)
            let sample = window.convertToScreen(field.convert(text, to: nil))
            try await captureOwnedWindow(window, to: file)
            let data = try await Task.detached { try Data(contentsOf: file) }.value
            guard window.isKeyWindow, window.frame == frame,
                  field.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name,
                  frame.contains(sample), let bitmap = NSBitmapImageRep(data: data),
                  abs(CGFloat(bitmap.pixelsWide) / frame.width - CGFloat(bitmap.pixelsHigh) / frame.height) < 0.02 else {
                throw Failure(message: "The Glass filter capture geometry, focus or appearance changed")
            }
            var reading = try UIVerification.searchTextPixels(bitmap, sample: sample, bounds: frame, flipped: false)
            reading["appearance"] = appearance.rawValue
            let spread = reading["textLuminanceSpread"] as? Double ?? 0
            let mean = reading["meanTextRectangleLuminance"] as? Double ?? 1
            reading["legible"] = spread > 0.08 && (appearance == .light || mean < 0.95)
            readings.append(reading)
        }
        let passed = readings.allSatisfy { $0["legible"] as? Bool == true }
        let report = ["passed": passed, "readings": readings,
                      "boundary": "Actual focused browser window, Light then Dark, no external backdrop assertion"] as [String: Any]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("glass-browser-legibility.json"), options: .atomic)
        guard passed else { throw Failure(message: "The visible Glass filter lost text contrast") }
    }

    /// Debug qualification may capture only a known window owned by this process.
    static func captureOwnedWindow(_ window: NSWindow, to png: URL) async throws {
        guard NSApplication.shared.windows.contains(where: { $0 === window }), window.isVisible else {
            throw Failure(message: "Refused a window outside this application")
        }
        try await captureExactWindow(window.windowNumber, to: png)
    }

    private static func captureExactWindow(_ number: Int, to png: URL) async throws {
        guard number > 0 else { throw Failure(message: "Refused invalid browser capture target") }
        try await Task.detached { try captureExactWindowWorker(number, to: png) }.value
    }

    /// Synchronous by design; called only from the detached capture task.
    nonisolated private static func captureExactWindowWorker(_ number: Int, to png: URL) throws {
        let process = Process()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(number), png.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + 10) == .success else {
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
            throw Failure(message: "Exact app-window capture timed out; no desktop capture or permission change attempted")
        }
        guard process.terminationStatus == 0 else {
            throw Failure(message: "Exact app-window capture unavailable; no desktop capture or permission change attempted")
        }
    }

    private static func sample(_ bitmap: NSBitmapImageRep, window: NSWindow, points: [NSPoint],
                               leadingMargin: CGFloat = 0, captureWidth: CGFloat? = nil) throws -> [[Double]] {
        let scaleX = CGFloat(bitmap.pixelsWide) / (captureWidth ?? window.frame.width)
        let scaleY = CGFloat(bitmap.pixelsHigh) / window.frame.height
        guard abs(scaleX - scaleY) < 0.02 else { throw Failure(message: "Browser capture includes a crop or shadow") }
        return try points.map { point in
            let x = Int((point.x + leadingMargin) * scaleX)
            let y = Int((window.frame.height - point.y) * scaleY)
            guard x >= 0, x < bitmap.pixelsWide, y >= 0, y < bitmap.pixelsHigh,
                  let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                throw Failure(message: "Browser sample falls outside captured pixels")
            }
            return [Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent), Double(color.alphaComponent)]
        }
    }

    private static func channelSpread(_ samples: [[Double]]) -> Double {
        let values: [Double] = (0..<3).map { channel -> Double in
            let components: [Double] = samples.map { $0[channel] }
            return (components.max() ?? 0) - (components.min() ?? 0)
        }
        return values.max() ?? 0
    }

    /// Only feed the PNG captured from this exact generated probe window, with
    /// screencapture's shadow excluded (-o). No capture is requested by this helper.
    /// A flat Regular row over six distinct bands goes red; the opaque row is the
    /// negative control. This measures transmitted contrast.
    static func verifyCompositedProbeCapture(at png: URL, for window: NSWindow) throws -> [String: Any] {
        guard window.title == "Mac Explorer — generated glass material probe",
              let bitmap = NSBitmapImageRep(data: try Data(contentsOf: png)),
              window.frame.width > 0, window.frame.height > 0 else {
            throw Failure(message: "Missing exact generated probe capture")
        }
        let scaleX = CGFloat(bitmap.pixelsWide) / window.frame.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / window.frame.height
        guard abs(scaleX - scaleY) < 0.02 else {
            throw Failure(message: "Probe capture dimensions include a crop or shadow")
        }
        func spread(at contentY: CGFloat) throws -> Double {
            var samples: [[CGFloat]] = []
            for index in 0..<6 {
                let point = window.contentView!.convert(NSPoint(x: 75 + CGFloat(index) * 150, y: contentY), to: nil)
                let x = Int(point.x * scaleX)
                let y = Int((window.frame.height - point.y) * scaleY)
                guard x >= 0, x < bitmap.pixelsWide, y >= 0, y < bitmap.pixelsHigh,
                      let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    throw Failure(message: "Probe sample falls outside generated pixels")
                }
                samples.append([color.redComponent, color.greenComponent, color.blueComponent])
            }
            let channelSpreads: [CGFloat] = (0..<3).map { channel -> CGFloat in
                let values: [CGFloat] = samples.map { $0[channel] }
                return values.max()! - values.min()!
            }
            return Double(channelSpreads.max()!)
        }
        let regular = try spread(at: 270)
        let clear = try spread(at: 160)
        let solid = try spread(at: 50)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let expectsNative: Bool
        if #available(macOS 26.0, *) { expectsNative = !reduced } else { expectsNative = false }
        let passed = solid < 0.025 && (!expectsNative || regular > solid + 0.035)
        let report: [String: Any] = [
            "transmittedColorPassed": passed, "regularChannelSpread": regular,
            "clearChannelSpread": clear, "opaqueControlChannelSpread": solid,
            "reduceTransparency": reduced, "windowNumber": window.windowNumber,
            "measurementBoundary": "Exact app-window capture; six generated-band samples, below labels; no subjective appearance claim",
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: png.deletingLastPathComponent().appendingPathComponent("glass-composited-probe.json"), options: .atomic)
        guard passed else { throw Failure(message: "Regular glass did not transmit generated background color above the opaque control; inspect glass-composited-probe.json") }
        return report
    }

    private static func probeContent(_ title: String) -> NSView {
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        let text = NSTextField(labelWithString: title)
        text.font = .systemFont(ofSize: 15, weight: .semibold)
        text.textColor = .labelColor
        text.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            text.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
        ])
        return content
    }

    private static func nativeGlass(in view: NSView) -> NSView? {
        if #available(macOS 26.0, *), view is NSGlassEffectView { return view }
        for child in view.subviews {
            if let glass = nativeGlass(in: child) { return glass }
        }
        return nil
    }
}

@MainActor
private final class GlassProbeBackdrop: NSView {
    var brightnessOffset: CGFloat = 0 { didSet { needsDisplay = true } }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let shades: [CGFloat] = [0.29, 0.77, 0.41, 0.70, 0.23, 0.85]
        let width = bounds.width / CGFloat(shades.count)
        for (index, shade) in shades.enumerated() {
            NSColor(white: shade + brightnessOffset, alpha: 1).setFill()
            NSRect(x: CGFloat(index) * width, y: 0, width: width + 1, height: bounds.height).intersection(dirtyRect).fill()
        }
    }
}

@MainActor
private final class GlassProbeOpaque: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.intersection(dirtyRect).fill()
    }
}

#endif
