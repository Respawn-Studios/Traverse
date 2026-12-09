import AppKit
import ApplicationServices
import Combine
import ExplorerCore
import Foundation
import ServiceManagement

/// Application-owned coordinator for Desktop folder & mounted-drive double-click
/// interception and optional Launch at Login (`SMAppService.mainApp`).
///
/// The active `CGEventTap` runs ONLY when:
/// 1. This is not an automated verification/qualification launch,
/// 2. This edition permits default-folder changes,
/// 3. Traverse is currently the active Default Folder App (`NSFileViewer` or `public.folder`),
/// 4. The user has `interceptsDesktopFolderDoubleClicks` enabled, AND
/// 5. Accessibility permission (`AXIsProcessTrusted()`) is granted.
@MainActor final class ApplicationDesktopInterception: ObservableObject {
    enum LoginItemStatus: Equatable {
        case enabled
        case requiresApproval
        case notRegistered
        case unavailable
    }

    static let shared = ApplicationDesktopInterception()

    @Published private(set) var isAccessibilityTrusted = false
    @Published private(set) var isTapActive = false
    @Published private(set) var isDefaultFolderApp = false
    @Published private(set) var loginItemStatus = LoginItemStatus.unavailable
    @Published private(set) var lastStatusNote: String?

    private var settings: BrowserSettings?
    private weak var router: ExternalFileViewerRouter?
    private var permitsChanges = false
    private var isVerification = true
    private var tapEngine: DesktopEventTapEngine?
    private var cancellables: Set<AnyCancellable> = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var permissionWatchTask: Task<Void, Never>?
    private var defaultCheckTask: Task<Void, Never>?

    private init() {}

    func configure(
        settings: BrowserSettings,
        router: ExternalFileViewerRouter,
        permitsChanges: Bool,
        isVerification: Bool
    ) {
        self.settings = settings
        self.router = router
        self.permitsChanges = permitsChanges
        self.isVerification = isVerification
        cancellables.removeAll()
        removeWorkspaceObservers()

        guard permitsChanges, !isVerification else {
            stop()
            return
        }

        let engine = DesktopEventTapEngine { [weak router] targetURL in
            Task { @MainActor in
                ApplicationDiagnostics.shared.event(.open, .admitted, context: .init(.incomingFolderService))
                router?.openFromDesktopDoubleClick(targetURL)
            }
        }
        tapEngine = engine
        installFinderPIDObservers(engine: engine)

        settings.$interceptsDesktopFolderDoubleClicks
            .dropFirst()
            .sink { [weak self] _ in
                self?.reconcileTapState()
            }
            .store(in: &cancellables)

        if let coordinator = ApplicationFolderDefaults.shared.coordinator {
            coordinator.$current
                .dropFirst()
                .sink { [weak self] current in
                    guard let self else { return }
                    if let current, let traverse = coordinator.traverse {
                        self.isDefaultFolderApp = current.identifies(traverse)
                        self.reconcileTapState()
                    } else {
                        self.refreshState()
                    }
                }
                .store(in: &cancellables)
        }

        refreshState()
    }

    func refreshState() {
        guard permitsChanges, !isVerification else {
            isAccessibilityTrusted = false
            isTapActive = false
            isDefaultFolderApp = false
            loginItemStatus = .unavailable
            return
        }

        isAccessibilityTrusted = AXIsProcessTrusted()
        refreshLoginItemStatus()
        tapEngine?.refreshFinderPID()

        let expectedBundleID = Bundle.main.bundleIdentifier
        let expectedBundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        defaultCheckTask?.cancel()
        defaultCheckTask = Task { [weak self] in
            let isDefault = await Task.detached(priority: .utility) {
                Self.checkIsDefaultFolderApp(
                    expectedBundleID: expectedBundleID,
                    expectedBundlePath: expectedBundlePath
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            self.isDefaultFolderApp = isDefault
            self.reconcileTapState()
        }
    }

    func requestAccessibilityPermission() {
        guard permitsChanges, !isVerification else { return }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        isAccessibilityTrusted = trusted
        if trusted {
            permissionWatchTask?.cancel()
            permissionWatchTask = nil
            reconcileTapState()
            return
        }
        openAccessibilitySettings()
        startPermissionWatch()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard permitsChanges, !isVerification else { return }
        lastStatusNote = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastStatusNote = enabled
                ? "macOS could not register Traverse as a Login Item. Check System Settings -> General -> Login Items."
                : "macOS could not remove Traverse from Login Items."
        }
        refreshLoginItemStatus()
    }

    func stop() {
        permissionWatchTask?.cancel()
        permissionWatchTask = nil
        defaultCheckTask?.cancel()
        defaultCheckTask = nil
        tapEngine?.stop()
        isTapActive = false
    }

    private func startPermissionWatch() {
        permissionWatchTask?.cancel()
        permissionWatchTask = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                let trusted = AXIsProcessTrusted()
                if trusted != self.isAccessibilityTrusted {
                    self.isAccessibilityTrusted = trusted
                    self.reconcileTapState()
                }
                if trusted {
                    self.permissionWatchTask = nil
                    return
                }
            }
            self?.permissionWatchTask = nil
        }
    }

    private func reconcileTapState() {
        guard permitsChanges, !isVerification, let settings, let tapEngine else {
            tapEngine?.stop()
            isTapActive = false
            return
        }

        let shouldRun = isDefaultFolderApp
            && settings.interceptsDesktopFolderDoubleClicks
            && isAccessibilityTrusted

        if shouldRun {
            if !tapEngine.isRunning {
                let started = tapEngine.start()
                isTapActive = started
                if !started {
                    lastStatusNote = "macOS could not start Desktop double-click handling. Check Accessibility permission in System Settings."
                } else {
                    lastStatusNote = nil
                }
            } else {
                isTapActive = true
            }
        } else {
            tapEngine.stop()
            isTapActive = false
        }
    }

    private func refreshLoginItemStatus() {
        switch SMAppService.mainApp.status {
        case .enabled:
            loginItemStatus = .enabled
        case .requiresApproval:
            loginItemStatus = .requiresApproval
        case .notRegistered:
            loginItemStatus = .notRegistered
        case .notFound:
            loginItemStatus = .unavailable
        @unknown default:
            loginItemStatus = .unavailable
        }
    }

    private func installFinderPIDObservers(engine: DesktopEventTapEngine) {
        let center = NSWorkspace.shared.notificationCenter
        let launchToken = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak engine] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.finder" else { return }
            engine?.setFinderPID(app.processIdentifier)
        }
        let quitToken = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak engine] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.finder" else { return }
            engine?.setFinderPID(0)
        }
        workspaceObservers = [launchToken, quitToken]
        engine.refreshFinderPID()
    }

    private func removeWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            center.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private nonisolated static func checkIsDefaultFolderApp(
        expectedBundleID: String?,
        expectedBundlePath: String
    ) -> Bool {
        guard let expectedBundleID, !expectedBundleID.isEmpty else { return false }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        if let viewerBundleID = CFPreferencesCopyAppValue("NSFileViewer" as CFString, kCFPreferencesAnyApplication) as? String,
           !viewerBundleID.isEmpty {
            return viewerBundleID == expectedBundleID
        }
        if let folderAppURL = NSWorkspace.shared.urlForApplication(toOpen: .folder) {
            if folderAppURL.standardizedFileURL.path == expectedBundlePath {
                return true
            }
            if let bundleID = Bundle(url: folderAppURL)?.bundleIdentifier {
                return bundleID == expectedBundleID
            }
        }
        return false
    }
}

/// Low-level `CGEventTap` + `AXUIElement` desktop double-click pre-filter.
/// Strictly fail-open: every unrecognized event, non-Finder element, inline
/// rename field, regular Finder window, package, file, or modified click passes
/// through untouched to macOS.
private final class DesktopEventTapEngine: @unchecked Sendable {
    private static let axTimeoutSeconds: Float = 0.08
    private static let maxSwallowUpDelaySeconds: CFAbsoluteTime = 1.5

    private let onMatch: @Sendable (URL) -> Void
    private let systemWideElement = AXUIElementCreateSystemWide()
    private let desktopURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.standardizedFileURL

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var swallowNextLeftMouseUp = false
    private var swallowedDownTime: CFAbsoluteTime = 0
    private var cachedFinderPID: pid_t = 0

    var isRunning: Bool { eventTap != nil }

    init(onMatch: @escaping @Sendable (URL) -> Void) {
        self.onMatch = onMatch
        AXUIElementSetMessagingTimeout(systemWideElement, Self.axTimeoutSeconds)
        refreshFinderPID()
    }

    deinit {
        stop()
    }

    func setFinderPID(_ pid: pid_t) {
        cachedFinderPID = pid
    }

    func refreshFinderPID() {
        cachedFinderPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
            .first?.processIdentifier ?? 0
    }

    func start() -> Bool {
        guard eventTap == nil, AXIsProcessTrusted() else { return eventTap != nil }
        refreshFinderPID()

        let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let engine = Unmanaged<DesktopEventTapEngine>.fromOpaque(userInfo).takeUnretainedValue()
                return engine.handleEvent(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        runLoopSource = nil
        swallowNextLeftMouseUp = false
        swallowedDownTime = 0
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseUp {
            if swallowNextLeftMouseUp {
                swallowNextLeftMouseUp = false
                if (CFAbsoluteTimeGetCurrent() - swallowedDownTime) < Self.maxSwallowUpDelaySeconds {
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .leftMouseDown else {
            return Unmanaged.passUnretained(event)
        }

        let clickState = event.getIntegerValueField(.mouseEventClickState)
        let flags = event.flags
        guard DesktopClickModifierPolicy.shouldInspect(
            clickState: clickState,
            command: flags.contains(.maskCommand),
            option: flags.contains(.maskAlternate),
            control: flags.contains(.maskControl),
            shift: flags.contains(.maskShift)
        ) else {
            return Unmanaged.passUnretained(event)
        }

        let point = event.location
        guard let targetURL = desktopTargetURL(at: point) else {
            return Unmanaged.passUnretained(event)
        }

        swallowNextLeftMouseUp = true
        swallowedDownTime = CFAbsoluteTimeGetCurrent()
        onMatch(targetURL)
        return nil
    }

    private func desktopTargetURL(at point: CGPoint) -> URL? {
        var hitElement: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(
            systemWideElement,
            Float(point.x),
            Float(point.y),
            &hitElement
        )
        guard err == .success, let element = hitElement else { return nil }

        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid > 0 else { return nil }
        if cachedFinderPID > 0 {
            guard pid == cachedFinderPID else { return nil }
        } else {
            guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" else {
                return nil
            }
            cachedFinderPID = pid
        }

        var chain: [DesktopAccessibilityNode] = []
        chain.reserveCapacity(6)
        var current: AXUIElement? = element
        for index in 0..<6 {
            guard let node = current else { break }
            AXUIElementSetMessagingTimeout(node, Self.axTimeoutSeconds)
            let role = axString(node, kAXRoleAttribute)
            let subrole = axString(node, kAXSubroleAttribute)
            let roleDescription = axString(node, kAXRoleDescriptionAttribute)
            let description = axString(node, kAXDescriptionAttribute)
            let url = index < 3 ? axURL(node) : nil
            let frame = (url != nil) ? axFrame(node) : nil
            chain.append(DesktopAccessibilityNode(
                role: role,
                subrole: subrole,
                roleDescription: roleDescription,
                description: description,
                url: url,
                frame: frame
            ))
            current = axParent(node)
        }

        guard let rawURL = DesktopAccessibilityFilter.extractIconURL(chain: chain, clickPoint: point) else {
            return nil
        }
        return DesktopTargetClassifier.classify(rawURL, desktopURL: desktopURL)
    }

    private func axParent(_ element: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &ref) == .success,
              let val = ref,
              CFGetTypeID(val) == AXUIElementGetTypeID() else { return nil }
        return (val as! AXUIElement)
    }

    private func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axURL(_ element: AXUIElement) -> URL? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &ref) == .success,
              let val = ref else { return nil }
        if let url = val as? URL { return url }
        if let str = val as? String { return URL(string: str) }
        return nil
    }

    private func axFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
