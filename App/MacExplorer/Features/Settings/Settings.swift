import AppKit
import Combine
@_spi(ApplicationOwnership) import FileOperations
import ExplorerCore
import LocalStorage
import SwiftUI
import StorageAnalysis

typealias KeyboardProfile = BrowserKeyboardPreset

typealias BrowserViewMode = DirectoryViewMode
extension DirectoryViewMode {
    var symbolName: String {
        switch self {
        case .details: "tablecells"
        case .list: "list.bullet"
        case .icons: "square.grid.2x2"
        case .columns: "rectangle.split.3x1"
        }
    }
}

enum BrowserRowDensity: String, CaseIterable, Codable, Identifiable {
    case comfortable = "Comfortable"
    case compact = "Compact"
    var id: Self { self }
    var rowHeight: CGFloat { self == .compact ? 20 : 25 }
}

enum NavigationStyle: String, CaseIterable, Codable, Identifiable {
    case glass = "Glass"
    case solid = "Solid"
    var id: Self { self }
}

enum OperationIndicatorPosition: String, CaseIterable, Codable, Identifiable {
    case statusBar = "Bottom status area"
    case navigation = "Navigation"
    var id: Self { self }
}

enum TransferMetadataPreference: String, CaseIterable, Codable, Identifiable {
    case strict = "Strict preservation"
    case destinationOwnership = "Native owner/group"
    var id: Self { self }
    var policy: TransferMetadataPolicy { self == .strict ? .strict : .destinationOwnership }
}

enum BrowserDefaultSearchScope: String, CaseIterable, Codable {
    case filter = "Filter loaded items"
    case folder = "Search Folder"
    case thisMac = "Search This Mac"
    var index: Int { Self.allCases.firstIndex(of: self)! }
}

enum BrowserStartupMode: String, CaseIterable, Codable {
    case computer = "This Mac"
    case lastSession = "Last session"
    case profile = "Saved profile"
}

enum BrowserNewTabDestination: String, CaseIterable, Codable, Identifiable {
    case computer, home, currentFolder
    var id: Self { self }
    var title: String {
        switch self { case .computer: "This Mac"; case .home: "Home"; case .currentFolder: "Current folder" }
    }
    func location(current: BrowserLocation, home: URL?) -> BrowserLocation {
        switch self {
        case .computer: .computer
        case .home: home.map(BrowserLocation.directory) ?? .computer
        // Supported cloud tabs open an independently checked listing in the
        // browser action. Generic location-only navigation is local.
        case .currentFolder: current.isRemote ? .computer : current
        }
    }
}

enum CloudTextOpenMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case editable = "Open directly in Edit Mode"
    case readOnlyWithEditButton = "Start Read-Only (1-click Edit button)"
    var id: Self { self }
}

enum BrowserExperiencePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case finder = "Finder"
    case explorer = "Explorer"
    case custom = "Custom"
    var id: Self { self }
}

enum ExternalTerminalApp: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic = "Automatic (System Terminal)"
    case terminal = "Terminal"
    case iterm2 = "iTerm2"
    case warp = "Warp"
    case ghostty = "Ghostty"
    case kitty = "Kitty"
    case wezterm = "WezTerm"
    var id: Self { self }

    var bundleIdentifier: String? {
        switch self {
        case .automatic, .terminal: return "com.apple.Terminal"
        case .iterm2: return "com.googlecode.iterm2"
        case .warp: return "dev.warp.Warp-Stable"
        case .ghostty: return "com.mitchellh.ghostty"
        case .kitty: return "net.kovidgoyal.kitty"
        case .wezterm: return "com.github.wez.wezterm"
        }
    }
}

@MainActor
final class BrowserSettings: ObservableObject {
    nonisolated static let preferencesVersion = 22
    @Published private(set) var editorPreferences = EditorPreferences() { didSet { save() } }
    @discardableResult
    func updateEditorPreferences(_ value: EditorPreferences) -> Bool {
        guard value.isValid else { return false }
        if value.openingRules != editorPreferences.openingRules {
            var proposed = Saved(self)
            proposed.editorPreferences = value
            guard let snapshot = try? JSONEncoder().encode(proposed),
                  (try? CopyPreviewPreferencePersistence.preparedData(snapshot,
                    receipt: groupedCopyPreview ? copyPreviewReceipt : nil, disclosed: copyPreviewDisclosureAccepted)) != nil else { return false }
        }
        editorPreferences = value
        return true
    }
    @Published var interfaceSize = InterfaceSize.standard { didSet { save() } }
    // Preserve the old settings field for profiles shared with earlier builds.
    private var previousFolderApplication: URL?
    @Published var newTabDestination = BrowserNewTabDestination.computer { didSet { save() } }
    @Published var interceptsDesktopFolderDoubleClicks = true { didSet { save() } }
    @Published var opensArchivesInTraverse = true { didSet { save() } }
    @Published var quickCompressionFormat = ArchiveCreationFormat.zip { didSet { save() } }
    @Published var alwaysReviewArchiveCopies = false { didSet { save() } }
    @Published var asksBeforeMovingToTrash = false { didSet { save() } }
    @Published var cloudPreferences = CloudInteractionPreferences() { didSet { save() } }
    @Published private(set) var trashIndicator = TrashIndicatorPreferences() { didSet { save() } }
    func updateTrashIndicator(_ value: TrashIndicatorPreferences) {
        if value.isValid { trashIndicator = value }
    }
    @Published var diagnosticHistoryEnabled = true { didSet { save() } }
    @Published var appLogsEnabled = true { didSet { AppLog.configure(from: self); save() } }
    @Published var appLogRetentionDays = AppLogStore.defaultRetentionDays {
        didSet {
            let clamped = [1, 3, 7].contains(appLogRetentionDays) ? appLogRetentionDays : 3
            if appLogRetentionDays != clamped { appLogRetentionDays = clamped; return }
            AppLog.configure(from: self)
            save()
        }
    }
    @Published var appLogPrivacy: AppLogPrivacyMode = .strict { didSet { AppLog.configure(from: self); save() } }
    @Published var includeLogsInCrashReports = true { didSet { save() } }
    @Published var crashCaptureEnabled = true { didSet { save() } }
    @Published var automaticUpdateChecks = true { didSet { save() } }
    @Published var publicAutomaticUpdateChecks = false { didSet { save() } }
    @Published var publicLastUpdateCheck: Date? { didSet { save() } }
    @Published var updateNotices = UpdateNoticePreferences() { didSet { save() } }
    @Published var updateInvitationSaved = false { didSet { save() } }
    @Published var pendingUpdateBuild: UInt64 = 0 { didSet { save() } }
    @Published var privateNamesSources = PrivateNameSources.files { didSet { save() } }
    @Published var privateNamesAddressSuggestions = true { didSet { save() } }
    @Published var privateNamesAllowFollowing = false { didSet { save() } }
    @Published private(set) var privateNamesFollowingStatus = ""
    @Published var analysisChartStyle = StorageChartStyle.tilted { didSet { save() } }
    @Published var analysisIncludesApplicationDataByDefault = false { didSet { save() } }
    @Published var analysisKeepsResults = true { didSet { save() } }
    @Published var analysisRefreshesChangedFolders = true { didSet { save() } }
    @Published private(set) var analysisLocationChoices: [String: Bool] = [:] { didSet { save() } }
    func analysisPolicy(for root: URL) -> AnalysisMetadataPolicy {
        guard let key = Self.analysisLocationKey(root) else { return .standard }
        return (analysisLocationChoices[key] ?? analysisIncludesApplicationDataByDefault) ? .applicationData : .standard
    }
    func hasAnalysisChoice(for root: URL) -> Bool { Self.analysisLocationKey(root).map { analysisLocationChoices[$0] != nil } ?? false }
    func rememberAnalysisPolicy(_ policy: AnalysisMetadataPolicy, for root: URL, remember: Bool) {
        guard let key = Self.analysisLocationKey(root) else { return }
        if !remember { if analysisLocationChoices[key] != nil { analysisLocationChoices.removeValue(forKey: key) }; return }
        guard analysisLocationChoices[key] != nil || analysisLocationChoices.count < 64 else {
            preferencesPersistenceStatus = "64 analysis locations are already remembered. Clear saved locations before adding another."; return
        }
        if analysisLocationChoices[key] != (policy == .applicationData) { analysisLocationChoices[key] = policy == .applicationData }
    }
    func clearAnalysisLocationChoices() { analysisLocationChoices = [:] }
    private static func analysisLocationKey(_ root: URL) -> String? {
        guard root.isFileURL else { return nil }
        let key = root.standardizedFileURL.path
        guard key.hasPrefix("/"), key.utf8.count <= 1024, !key.utf8.contains(0) else { return nil }
        return key
    }
    @Published var analysisFolderPicker = AnalysisFolderPickerStyle.system { didSet { save() } }
    @Published var folderSummariesEnabled = true { didSet { save() } }
    @Published var folderSummaryDelay = 1.0 { didSet { save() } }
    @Published var driveHealthLiveUpdates = true { didSet { save() } }
    @Published private(set) var driveHealthPrivateBetaLiveOptIn = false { didSet { save() } }
    @Published var driveHealthIntervalSeconds = 1 { didSet { save() } }
    var driveHealthLiveUpdatesSelected: Bool {
        driveHealthLiveUpdates && (!DriveHealthFeature.requiresLiveOptIn || driveHealthPrivateBetaLiveOptIn)
    }
    func setDriveHealthLiveUpdates(_ enabled: Bool) {
        if DriveHealthFeature.requiresLiveOptIn { driveHealthPrivateBetaLiveOptIn = enabled }
        driveHealthLiveUpdates = enabled
    }
    var storageStateDirectory: URL? { file?.deletingLastPathComponent() }
    @Published var symbolTolerantNames = true { didSet { save() } }
    @Published var defaultSearchScope = BrowserDefaultSearchScope.folder { didSet { save() } }
    @Published var addressPresentation = AddressSuggestionPresentation.both { didSet { save() } }
    @Published var addressSuggestionLimit = 8 { didSet { save() } }
    @Published var ranksAddressVisits = false { didSet { updateDirectoryVisits(); save() } }
    @Published var addressVisitEntryLimit = 200 { didSet { updateDirectoryVisits(); save() } }
    @Published var addressVisitDays = 30 { didSet { updateDirectoryVisits(); save() } }
    @Published var showsCommandRow = true { didSet { save() } }
    @Published var showsPathBar = false { didSet { save() } }
    @Published var showsTerminalButton = true { didSet { save() } }
    @Published var showsGitControls = true { didSet { save() } }
    @Published var showsGitIndexCounts = false { didSet { save() } }
    @Published var showsGitFileBadges = false { didSet { save() } }
    @Published var externalComparisonTool = ExternalComparisonTool.automatic { didSet { save() } }
    @Published var showsHiddenFiles = false { didSet { save() } }
    @Published var keyboardProfile = KeyboardProfile.explorer { didSet { save() } }
    @Published var customBehavior = BrowserBehaviorPreferences.explorer { didSet { save() } }
    @Published var shortcutPreferences = BrowserShortcutPreferences() { didSet { save() } }
    private var cachedShortcuts: (BrowserBehaviorPreferences, BrowserShortcutPreferences, BrowserShortcutMap)?
    var effectiveShortcutPreferences: BrowserShortcutPreferences { keyboardProfile == .custom ? shortcutPreferences : .init() }
    var shortcutMap: BrowserShortcutMap {
        let preferences = effectiveShortcutPreferences
        if let cachedShortcuts, cachedShortcuts.0 == behavior, cachedShortcuts.1 == preferences { return cachedShortcuts.2 }
        let map = BrowserShortcutMap(behavior: behavior, preferences: preferences)
        cachedShortcuts = (behavior, preferences, map)
        return map
    }
    @Published private(set) var preferencesPersistenceStatus = ""
    @Published private(set) var keyboardConfigurationStatus = ""
    var behavior: BrowserBehaviorPreferences { .effective(preset: keyboardProfile, custom: customBehavior) }

    func customizeBehavior() {
        let current = behavior
        let wasRestoring = restoring; restoring = true
        if keyboardProfile != .custom { shortcutPreferences = .init() }
        customBehavior = current
        keyboardProfile = .custom
        restoring = wasRestoring; save()
    }

    func resetCustomBehavior() {
        let wasRestoring = restoring; restoring = true
        customBehavior = .explorer; shortcutPreferences = .init()
        restoring = wasRestoring; keyboardConfigurationStatus = ""; save()
    }
    func updateCustomBehavior(_ change: (inout BrowserBehaviorPreferences) -> Void) {
        let base = keyboardProfile == .custom ? customBehavior : behavior
        var proposed = base; change(&proposed)
        guard BrowserShortcutMap(behavior: proposed, preferences: shortcutPreferences).issues.isEmpty else {
            keyboardConfigurationStatus = "These behavior choices conflict with a custom shortcut. Change or clear that binding first."
            return
        }
        let wasRestoring = restoring; restoring = true
        customBehavior = proposed
        if keyboardProfile != .custom { keyboardProfile = .custom }
        restoring = wasRestoring
        keyboardConfigurationStatus = ""
        save()
    }

    var activeExperiencePreset: BrowserExperiencePreset {
        let matchesFinder = keyboardProfile == .mac && showsPathBar && !showsCommandRow
            && !foldersFirst && !showsFileExtensions && showsSidebarEject
            && showsFinderTagDots && showsSidebarTags && newTabDestination == .home
        if matchesFinder { return .finder }
        let matchesExplorer = keyboardProfile == .explorer && !showsPathBar && showsCommandRow
            && foldersFirst && showsFileExtensions && !showsSidebarEject
            && !showsFinderTagDots && !showsSidebarTags && newTabDestination == .computer
        if matchesExplorer { return .explorer }
        return .custom
    }

    func applyExperiencePreset(_ preset: BrowserExperiencePreset) {
        guard preset != .custom else { return }
        let wasRestoring = restoring; restoring = true
        switch preset {
        case .finder:
            keyboardProfile = .mac
            showsPathBar = true
            showsCommandRow = false
            foldersFirst = false
            showsFileExtensions = false
            showsSidebarEject = true
            showsFinderTagDots = true
            showsSidebarTags = true
            newTabDestination = .home
        case .explorer:
            keyboardProfile = .explorer
            showsPathBar = false
            showsCommandRow = true
            foldersFirst = true
            showsFileExtensions = true
            showsSidebarEject = false
            showsFinderTagDots = false
            showsSidebarTags = false
            newTabDestination = .computer
        case .custom:
            break
        }
        restoring = wasRestoring
        save()
    }
    lazy var directoryVisits: BrowserDirectoryVisits = {
        let visits = BrowserAddressServices.visits(at: file?.deletingLastPathComponent())
        visits.configure(enabled: ranksAddressVisits, policy: visitPolicy)
        return visits
    }()
    private func updateDirectoryVisits() {
        guard !restoring else { return }
        directoryVisits.configure(enabled: ranksAddressVisits, policy: visitPolicy)
    }
    var visitPolicy: DirectoryVisitPolicy { .init(maximumEntries: addressVisitEntryLimit, retentionDays: addressVisitDays) }

    @Published var appearance = BrowserAppearance.system { didSet { save() } }
    @Published var motion = BrowserMotionPreferences() { didSet { save() } }
    @Published var paneFocus = PaneFocusPreferences() { didSet { save() } }
    private var syncingTheme = false
    @Published var theme: TraverseThemeConfiguration = .systemNative {
        didSet {
            if !syncingTheme {
                syncLegacyGlassFieldsFromTheme()
            }
            save()
        }
    }
    @Published var navigationStyle = NavigationStyle.glass {
        didSet {
            if !syncingTheme { syncThemeFromLegacyGlassFields() }
            save()
        }
    }
    @Published var glassNavigation = true {
        didSet {
            if !syncingTheme { syncThemeFromLegacyGlassFields() }
            save()
        }
    }
    @Published var glassSidebar = true {
        didSet {
            if !syncingTheme { syncThemeFromLegacyGlassFields() }
            save()
        }
    }
    @Published var glassStatusBar = true {
        didSet {
            if !syncingTheme { syncThemeFromLegacyGlassFields() }
            save()
        }
    }
    @Published var glassFileContent = false {
        didSet {
            if !syncingTheme { syncThemeFromLegacyGlassFields() }
            save()
        }
    }

    private func syncLegacyGlassFieldsFromTheme() {
        syncingTheme = true
        defer { syncingTheme = false }
        InterfaceAccent.themeAccentOverride = theme.globalAccent
        let anyGlass = theme.anySectionUsesLiquidGlass
        navigationStyle = anyGlass ? .glass : .solid
        // Only update individual glass-area preferences when at least one section
        // uses Liquid Glass, so switching master Surface Style to Solid and back
        // remembers which areas had glass enabled.
        if anyGlass {
            glassNavigation = theme.effectiveTheme(for: .navigationBar).material == .liquidGlass
            glassSidebar = theme.effectiveTheme(for: .sidebar).material == .liquidGlass
            glassStatusBar = theme.effectiveTheme(for: .statusBar).material == .liquidGlass
            glassFileContent = theme.effectiveTheme(for: .fileContent).material == .liquidGlass
        }
    }

    private func syncThemeFromLegacyGlassFields() {
        syncingTheme = true
        defer { syncingTheme = false }
        var updated = theme
        if navigationStyle == .solid {
            updated.global.material = .solid
            for section in TraverseThemeSection.allCases {
                if var over = updated.sectionOverrides[section] {
                    over.material = .solid
                    updated.sectionOverrides[section] = over
                }
            }
        } else {
            updated.global.material = .liquidGlass
            if updated.global.transparency < 0.05 {
                updated.global.transparency = 0.55
            }
            func syncSection(_ section: TraverseThemeSection, glass: Bool) {
                let desired: TraverseSurfaceMaterial = glass ? .liquidGlass : .solid
                if var over = updated.sectionOverrides[section] {
                    over.material = desired
                    if desired == .liquidGlass && over.transparency < 0.05 {
                        over.transparency = section.isHighDensityTextSurface ? 0.30 : updated.global.transparency
                    } else if desired == .solid {
                        over.transparency = 0
                    }
                    // Prune redundant override when it matches global completely.
                    if over == updated.global {
                        updated.sectionOverrides.removeValue(forKey: section)
                    } else {
                        updated.sectionOverrides[section] = over
                    }
                } else if updated.global.material != desired {
                    var over = updated.global
                    over.material = desired
                    if desired == .solid {
                        over.transparency = 0
                    } else if over.transparency < 0.05 {
                        over.transparency = section.isHighDensityTextSurface ? 0.30 : 0.55
                    }
                    updated.sectionOverrides[section] = over
                }
            }
            syncSection(.navigationBar, glass: glassNavigation)
            syncSection(.titleAndTabs, glass: glassNavigation)
            syncSection(.sidebar, glass: glassSidebar)
            syncSection(.statusBar, glass: glassStatusBar)
            syncSection(.fileContent, glass: glassFileContent)
        }
        InterfaceAccent.themeAccentOverride = updated.globalAccent
        theme = updated
    }
    @Published private(set) var initialSetupCompleted = false
    @Published var editorTourCompleted = false { didSet { save() } }
    @Published var restoresSession = true {
        didSet {
            if !restoring, !updatingStartup { updatingStartup = true; startupMode = restoresSession ? .lastSession : .computer; updatingStartup = false }
            save()
        }
    }
    @Published var startupMode = BrowserStartupMode.lastSession {
        didSet {
            if !restoring, !updatingStartup { updatingStartup = true; restoresSession = startupMode == .lastSession; updatingStartup = false }
            save()
        }
    }
    @Published var startupProfileID: UUID? { didSet { save() } }
    @Published private(set) var changingStartup = false
    private var updatingStartup = false
    @Published var autoRefreshFolders = true { didSet { save() } }
    @Published var operationIndicatorPosition = OperationIndicatorPosition.statusBar { didSet { save() } }
    @Published var showsDockProgress = true { didSet { save() } }
    @Published var reviewsRecoveryAtStartup = true { didSet { save() } }
    @Published var autoSettleVerifiedOperations = true { didSet { save() } }
    @Published var quietOperationFeedback = true { didSet { save() } }
    @Published var confirmCloudTrash = false { didSet { save() } }
    @Published var cloudTextOpenMode = CloudTextOpenMode.editable { didSet { save() } }
    @Published var preferredTerminalApp = ExternalTerminalApp.automatic { didSet { save() } }
    @Published var tabSwitchesPanes = false { didSet { save() } }
    @Published private(set) var operationReviewAcknowledgements: [OperationReviewAcknowledgement] = [] { didSet { save() } }

    func setOperationReviewAcknowledged(_ acknowledgement: OperationReviewAcknowledgement, acknowledged: Bool) {
        _ = setOperationReviewsAcknowledged([acknowledgement], acknowledged: acknowledged)
    }
    func setOperationReviewsAcknowledged(_ acknowledgements: Set<OperationReviewAcknowledgement>, acknowledged: Bool,
                                         discarding obsolete: Set<OperationReviewAcknowledgement> = []) -> Bool {
        let records = Set(acknowledgements.map(\.recordKey))
        var next = operationReviewAcknowledgements.filter { !records.contains($0.recordKey) && !obsolete.contains($0) }
        if acknowledged { next.append(contentsOf: acknowledgements.sorted { $0.recordID.uuidString < $1.recordID.uuidString }) }
        guard next.count <= OperationReviewAcknowledgement.limit else { return false }
        operationReviewAcknowledgements = next
        return true
    }
    @Published var transferMetadata = TransferMetadataPreference.strict { didSet { save() } }
    @Published var conflictPreferences = TransferConflictPreferences() { didSet { save() } }
    @Published var showsSidebarEject = false { didSet { save() } }
    @Published var renamesSelectedNameOnClick = true { didSet { save() } }
    @Published var showsDriveStatus = false { didSet { save() } }
    @Published var showsEmptyNetworkStorage = true { didSet { save() } }
    @Published var expandsNetworkStorage = true { didSet { save() } }
    @Published var hiddenEjectVolumes: [UUID] = [] { didSet { save() } }
    @Published var hiddenEjectSessions: Set<UUID> = []
    @Published var ejectNewWorkPolicy = EjectNewWorkPolicy.requireCancel { didSet { save() } }
    @Published var groupedCopyPreview = false { didSet { save() } }
    @Published private(set) var copyPreviewReceipt: CopyPreviewActivationReceipt?
    @Published private(set) var copyPreviewDisclosureAccepted = false
    @Published var copyPreviewStatus = ""
    var copyExecutionRequest: CopyExecutionRequest { groupedCopyPreview ? .previewIfAvailable : .standard }
    @Published var recoveryMaintenanceStatus = ""
    @Published var viewMode = BrowserViewMode.details { didSet { save() } }
    @Published var rowDensity = BrowserRowDensity.comfortable { didSet { save() } }
    @Published var showsFileExtensions = true { didSet { save() } }
    @Published var showsFileThumbnails = true { didSet { save() } }
    @Published var showsFinderTagDots = true { didSet { save() } }
    @Published var tintsTaggedFolders = true { didSet { save() } }
    @Published var showsSidebarTags = true { didSet { save() } }
    @Published var foldersFirst = true { didSet { save() } }
    @Published var showsModifiedColumn = true { didSet { save() } }
    @Published var showsKindColumn = true { didSet { save() } }
    @Published var showsSizeColumn = true { didSet { save() } }
    @Published var showsCreatedColumn = false { didSet { save() } }
    @Published var showsAccessedColumn = false { didSet { save() } }
    @Published var showsExtensionColumn = false { didSet { save() } }
    private let file: URL?
    private var persistence: CopyPreviewPreferencePersistence?
    private var restoring = false
    private var persistenceBlocked = false
    var canPersistCopyPreview: Bool { !persistenceBlocked && persistence != nil }

    private struct Saved: Codable {
        var version = BrowserSettings.preferencesVersion
        var editorPreferences = EditorPreferences()
        var newTabDestination = BrowserNewTabDestination.computer
        var opensArchivesInTraverse = true
        var quickCompressionFormat = ArchiveCreationFormat.zip
        var alwaysReviewArchiveCopies = false
        var asksBeforeMovingToTrash = false
        var cloudPreferences = CloudInteractionPreferences()
        var trashIndicator = TrashIndicatorPreferences()
        var interfaceSize = InterfaceSize.standard
        var previousFolderApplication: URL?
        var motion = BrowserMotionPreferences()
        var privateNamesSources = PrivateNameSources.files
        var privateNamesAddressSuggestions = true
        var privateNamesAllowFollowing = false
        var analysisChartStyle = StorageChartStyle.tilted
        var analysisIncludesApplicationDataByDefault = false
        var analysisKeepsResults = true
        var analysisRefreshesChangedFolders = true
        var analysisLocationChoices: [String: Bool] = [:]
        var analysisFolderPicker = AnalysisFolderPickerStyle.system
        var defaultSearchScope = BrowserDefaultSearchScope.folder
        var folderSummariesEnabled = true
        var folderSummaryDelay = 1.0
        var driveHealthLiveUpdates = true
        var driveHealthPrivateBetaLiveOptIn = false
        var driveHealthIntervalSeconds = 1
        var symbolTolerantNames = true
        var addressPresentation = AddressSuggestionPresentation.both
        var addressSuggestionLimit = 8
        var ranksAddressVisits = false
        var addressVisitEntryLimit = 200
        var addressVisitDays = 30
        var diagnosticHistoryEnabled = true
        var appLogsEnabled = true
        var appLogRetentionDays = AppLogStore.defaultRetentionDays
        var appLogPrivacy: AppLogPrivacyMode = .strict
        var includeLogsInCrashReports = true
        var crashCaptureEnabled = true
        var automaticUpdateChecks = true
        var publicAutomaticUpdateChecks = false
        var publicLastUpdateCheck: Date?
        var supportReminders = UpdateNoticePreferences()
        var updateInvitationSaved = false
        var pendingUpdateBuild: UInt64 = 0
        var showsCommandRow = true
        var showsPathBar = false
        var showsTerminalButton = true
        var showsGitControls = true
        var showsGitIndexCounts = false
        var showsGitFileBadges = false
        var externalComparisonTool = ExternalComparisonTool.automatic
        var showsHiddenFiles = false
        var keyboardProfile = KeyboardProfile.explorer
        var customBehavior = BrowserBehaviorPreferences.explorer
        var shortcutPreferences = BrowserShortcutPreferences()
        var appearance = BrowserAppearance.system
        var paneFocus = PaneFocusPreferences()
        var navigationStyle = NavigationStyle.glass
        var glassNavigation = true
        var glassSidebar = true
        var glassStatusBar = true
        var glassFileContent = false
        var theme: TraverseThemeConfiguration? = nil
        var initialSetupCompleted = false
        var editorTourCompleted = false
        var restoresSession = true
        var startupMode = BrowserStartupMode.lastSession
        var startupProfileID: UUID?
        var autoRefreshFolders = true
        var operationIndicatorPosition = OperationIndicatorPosition.statusBar
        var showsDockProgress = true
        var reviewsRecoveryAtStartup = true
        var autoSettleVerifiedOperations = true
        var quietOperationFeedback = true
        var confirmCloudTrash = false
        var cloudTextOpenMode = CloudTextOpenMode.editable
        var preferredTerminalApp = ExternalTerminalApp.automatic
        var tabSwitchesPanes = false
        var operationReviewAcknowledgements: [OperationReviewAcknowledgement] = []
        var transferMetadata = TransferMetadataPreference.strict
        var conflictPreferences = TransferConflictPreferences()
        var showsSidebarEject = false
        var renamesSelectedNameOnClick = true
        var showsDriveStatus = false
        var showsEmptyNetworkStorage = true
        var expandsNetworkStorage = true
        var hiddenEjectVolumes: [UUID] = []
        var ejectNewWorkPolicy = EjectNewWorkPolicy.requireCancel
        var groupedCopyPreview = false
        var copyPreviewActivationReceipt: CopyPreviewActivationReceipt?
        var copyPreviewDisclosureAccepted = false
        var viewMode = BrowserViewMode.details
        var rowDensity = BrowserRowDensity.comfortable
        var showsFileExtensions = true
        var showsFileThumbnails = true
        var showsFinderTagDots = true
        var tintsTaggedFolders = true
        var showsSidebarTags = true
        var foldersFirst = true
        var showsModifiedColumn = true
        var showsKindColumn = true
        var showsSizeColumn = true
        var showsCreatedColumn = false
        var showsAccessedColumn = false
        var showsExtensionColumn = false
        var interceptsDesktopFolderDoubleClicks = true

        enum CodingKeys: String, CodingKey {
            case newTabDestination, interfaceSize, previousFolderApplication, editorPreferences
            case opensArchivesInTraverse, quickCompressionFormat, alwaysReviewArchiveCopies, asksBeforeMovingToTrash, trashIndicator, cloudPreferences
            case privateNamesSources, privateNamesAddressSuggestions, privateNamesAllowFollowing
            case analysisChartStyle
            case analysisIncludesApplicationDataByDefault, analysisLocationChoices, analysisKeepsResults
            case analysisRefreshesChangedFolders
            case analysisFolderPicker
            case defaultSearchScope, symbolTolerantNames, folderSummariesEnabled, folderSummaryDelay
            case driveHealthLiveUpdates, driveHealthPrivateBetaLiveOptIn, driveHealthIntervalSeconds
            case addressPresentation, addressSuggestionLimit, ranksAddressVisits, addressVisitEntryLimit, addressVisitDays
            case version, showsCommandRow, showsPathBar, showsHiddenFiles, keyboardProfile, customBehavior, appearance, navigationStyle
            case showsTerminalButton, showsGitControls, showsGitIndexCounts, showsGitFileBadges, externalComparisonTool
            case diagnosticHistoryEnabled, appLogsEnabled, appLogRetentionDays, appLogPrivacy, includeLogsInCrashReports, crashCaptureEnabled
            case automaticUpdateChecks, publicAutomaticUpdateChecks, updateInvitationSaved, pendingUpdateBuild
            case publicLastUpdateCheck
            case supportReminders
            case shortcutPreferences
            case paneFocus
            case motion
            case glassNavigation, glassSidebar, glassStatusBar, glassFileContent, theme, restoresSession, autoRefreshFolders
            case initialSetupCompleted, editorTourCompleted
            case startupMode, startupProfileID
            case operationIndicatorPosition, showsDockProgress, reviewsRecoveryAtStartup, autoSettleVerifiedOperations, quietOperationFeedback, confirmCloudTrash, cloudTextOpenMode, preferredTerminalApp, tabSwitchesPanes, operationReviewAcknowledgements
            case transferMetadata, conflictPreferences, ejectNewWorkPolicy, groupedCopyPreview, showsSidebarEject, showsDriveStatus, renamesSelectedNameOnClick, hiddenEjectVolumes
            case showsEmptyNetworkStorage, expandsNetworkStorage
            case copyPreviewActivationReceipt, copyPreviewDisclosureAccepted
            case viewMode, rowDensity, showsFileExtensions, showsFileThumbnails, showsFinderTagDots, tintsTaggedFolders, showsSidebarTags, foldersFirst
            case showsModifiedColumn, showsKindColumn, showsSizeColumn
            case showsCreatedColumn, showsAccessedColumn, showsExtensionColumn
            case interceptsDesktopFolderDoubleClicks
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            privateNamesSources = try values.decodeIfPresent(PrivateNameSources.self, forKey: .privateNamesSources) ?? .files
            privateNamesAddressSuggestions = try values.decodeIfPresent(Bool.self, forKey: .privateNamesAddressSuggestions) ?? true
            privateNamesAllowFollowing = try values.decodeIfPresent(Bool.self, forKey: .privateNamesAllowFollowing) ?? false
            version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
            editorPreferences = try values.decodeIfPresent(EditorPreferences.self, forKey: .editorPreferences) ?? .init()
            newTabDestination = try values.decodeIfPresent(BrowserNewTabDestination.self, forKey: .newTabDestination) ?? .computer
            opensArchivesInTraverse = try values.decodeIfPresent(Bool.self, forKey: .opensArchivesInTraverse) ?? true
            quickCompressionFormat = try values.decodeIfPresent(ArchiveCreationFormat.self, forKey: .quickCompressionFormat) ?? .zip
            alwaysReviewArchiveCopies = try values.decodeIfPresent(Bool.self, forKey: .alwaysReviewArchiveCopies) ?? false
            asksBeforeMovingToTrash = try values.decodeIfPresent(Bool.self, forKey: .asksBeforeMovingToTrash) ?? false
            let decodedCloud = try values.decodeIfPresent(CloudInteractionPreferences.self, forKey: .cloudPreferences)
            cloudPreferences = decodedCloud?.isValid == true ? decodedCloud! : CloudInteractionPreferences()
            if let indicator = try? values.decodeIfPresent(TrashIndicatorPreferences.self, forKey: .trashIndicator), indicator.isValid {
                trashIndicator = indicator
            }
            interfaceSize = (try? values.decode(InterfaceSize.self, forKey: .interfaceSize)) ?? .standard
            previousFolderApplication = try values.decodeIfPresent(URL.self, forKey: .previousFolderApplication)
            if let url = previousFolderApplication, !Self.validApplicationURL(url) {
                throw DecodingError.dataCorruptedError(forKey: .previousFolderApplication, in: values, debugDescription: "Invalid previous folder app")
            }
            guard (1...BrowserSettings.preferencesVersion).contains(version) else {
                throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unsupported preferences version")
            }
            motion = try values.decodeIfPresent(BrowserMotionPreferences.self, forKey: .motion) ?? .init()
            initialSetupCompleted = try values.decodeIfPresent(Bool.self, forKey: .initialSetupCompleted) ?? false
            editorTourCompleted = try values.decodeIfPresent(Bool.self, forKey: .editorTourCompleted) ?? false
            analysisChartStyle = try values.decodeIfPresent(StorageChartStyle.self, forKey: .analysisChartStyle) ?? .tilted
            analysisIncludesApplicationDataByDefault = try values.decodeIfPresent(Bool.self, forKey: .analysisIncludesApplicationDataByDefault) ?? false
            analysisKeepsResults = try values.decodeIfPresent(Bool.self, forKey: .analysisKeepsResults) ?? true
            analysisRefreshesChangedFolders = try values.decodeIfPresent(Bool.self, forKey: .analysisRefreshesChangedFolders) ?? true
            analysisLocationChoices = try values.decodeIfPresent([String: Bool].self, forKey: .analysisLocationChoices) ?? [:]
            guard analysisLocationChoices.count <= 64, analysisLocationChoices.keys.allSatisfy({ key in
                key.hasPrefix("/") && key.utf8.count <= 1024 && !key.utf8.contains(0) && URL(fileURLWithPath: key).standardizedFileURL.path == key
            }) else { throw DecodingError.dataCorruptedError(forKey: .analysisLocationChoices, in: values, debugDescription: "Invalid analysis locations") }
            folderSummariesEnabled = try values.decodeIfPresent(Bool.self, forKey: .folderSummariesEnabled) ?? true
            analysisFolderPicker = try values.decodeIfPresent(AnalysisFolderPickerStyle.self, forKey: .analysisFolderPicker) ?? .system
            folderSummaryDelay = try values.decodeIfPresent(Double.self, forKey: .folderSummaryDelay) ?? 1
            guard folderSummaryDelay.isFinite, (0.3...5).contains(folderSummaryDelay) else {
                throw DecodingError.dataCorruptedError(forKey: .folderSummaryDelay, in: values, debugDescription: "Invalid folder summary delay")
            }
            driveHealthLiveUpdates = try values.decodeIfPresent(Bool.self, forKey: .driveHealthLiveUpdates) ?? true
            driveHealthPrivateBetaLiveOptIn = try values.decodeIfPresent(Bool.self, forKey: .driveHealthPrivateBetaLiveOptIn) ?? false
            driveHealthIntervalSeconds = try values.decodeIfPresent(Int.self, forKey: .driveHealthIntervalSeconds) ?? 1
            guard [1, 2, 5, 10, 30, 60].contains(driveHealthIntervalSeconds) else {
                throw DecodingError.dataCorruptedError(forKey: .driveHealthIntervalSeconds, in: values, debugDescription: "Invalid drive health interval")
            }
            symbolTolerantNames = try values.decodeIfPresent(Bool.self, forKey: .symbolTolerantNames) ?? true
            defaultSearchScope = try values.decodeIfPresent(BrowserDefaultSearchScope.self, forKey: .defaultSearchScope) ?? .folder
            addressPresentation = try values.decodeIfPresent(AddressSuggestionPresentation.self, forKey: .addressPresentation) ?? .both
            addressSuggestionLimit = try values.decodeIfPresent(Int.self, forKey: .addressSuggestionLimit) ?? 8
            ranksAddressVisits = try values.decodeIfPresent(Bool.self, forKey: .ranksAddressVisits) ?? false
            addressVisitEntryLimit = try values.decodeIfPresent(Int.self, forKey: .addressVisitEntryLimit) ?? 200
            addressVisitDays = try values.decodeIfPresent(Int.self, forKey: .addressVisitDays) ?? 30
            guard (3...12).contains(addressSuggestionLimit), (10...1_000).contains(addressVisitEntryLimit), (1...365).contains(addressVisitDays) else {
                throw DecodingError.dataCorruptedError(forKey: .addressSuggestionLimit, in: values, debugDescription: "Invalid address settings")
            }
            diagnosticHistoryEnabled = try values.decodeIfPresent(Bool.self, forKey: .diagnosticHistoryEnabled) ?? true
            appLogsEnabled = try values.decodeIfPresent(Bool.self, forKey: .appLogsEnabled) ?? true
            let rawRetention = try values.decodeIfPresent(Int.self, forKey: .appLogRetentionDays) ?? AppLogStore.defaultRetentionDays
            appLogRetentionDays = [1, 3, 7].contains(rawRetention) ? rawRetention : AppLogStore.defaultRetentionDays
            appLogPrivacy = try values.decodeIfPresent(AppLogPrivacyMode.self, forKey: .appLogPrivacy) ?? .strict
            includeLogsInCrashReports = try values.decodeIfPresent(Bool.self, forKey: .includeLogsInCrashReports) ?? true
            crashCaptureEnabled = try values.decodeIfPresent(Bool.self, forKey: .crashCaptureEnabled) ?? true
            automaticUpdateChecks = try values.decodeIfPresent(Bool.self, forKey: .automaticUpdateChecks) ?? true
            publicAutomaticUpdateChecks = try values.decodeIfPresent(Bool.self, forKey: .publicAutomaticUpdateChecks) ?? false
            publicLastUpdateCheck = try values.decodeIfPresent(Date.self, forKey: .publicLastUpdateCheck)
            supportReminders = try values.decodeIfPresent(UpdateNoticePreferences.self, forKey: .supportReminders) ?? .init()
            updateInvitationSaved = try values.decodeIfPresent(Bool.self, forKey: .updateInvitationSaved) ?? false
            pendingUpdateBuild = try values.decodeIfPresent(UInt64.self, forKey: .pendingUpdateBuild) ?? 0
            showsCommandRow = try values.decodeIfPresent(Bool.self, forKey: .showsCommandRow) ?? true
            showsPathBar = try values.decodeIfPresent(Bool.self, forKey: .showsPathBar) ?? false
            showsTerminalButton = try values.decodeIfPresent(Bool.self, forKey: .showsTerminalButton) ?? true
            showsGitControls = try values.decodeIfPresent(Bool.self, forKey: .showsGitControls) ?? true
            showsGitIndexCounts = try values.decodeIfPresent(Bool.self, forKey: .showsGitIndexCounts) ?? false
            showsGitFileBadges = try values.decodeIfPresent(Bool.self, forKey: .showsGitFileBadges) ?? false
            externalComparisonTool = try values.decodeIfPresent(ExternalComparisonTool.self, forKey: .externalComparisonTool) ?? .automatic
            showsHiddenFiles = try values.decodeIfPresent(Bool.self, forKey: .showsHiddenFiles) ?? false
            keyboardProfile = try values.decodeIfPresent(KeyboardProfile.self, forKey: .keyboardProfile) ?? .explorer
            customBehavior = try values.decodeIfPresent(BrowserBehaviorPreferences.self, forKey: .customBehavior) ?? .explorer
            shortcutPreferences = try values.decodeIfPresent(BrowserShortcutPreferences.self, forKey: .shortcutPreferences) ?? .init()
            let map = BrowserShortcutMap(behavior: .effective(preset: keyboardProfile, custom: customBehavior),
                                         preferences: keyboardProfile == .custom ? shortcutPreferences : .init())
            let customMap = BrowserShortcutMap(behavior: customBehavior, preferences: shortcutPreferences)
            guard map.issues.isEmpty, customMap.issues.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .shortcutPreferences, in: values, debugDescription: "Invalid or conflicting shortcuts")
            }
            appearance = try values.decodeIfPresent(BrowserAppearance.self, forKey: .appearance) ?? .system
            paneFocus = try values.decodeIfPresent(PaneFocusPreferences.self, forKey: .paneFocus) ?? .init()
            guard paneFocus.isValid else {
                throw DecodingError.dataCorruptedError(forKey: .paneFocus, in: values, debugDescription: "Invalid pane focus preference")
            }
            navigationStyle = try values.decodeIfPresent(NavigationStyle.self, forKey: .navigationStyle) ?? .glass
            glassNavigation = try values.decodeIfPresent(Bool.self, forKey: .glassNavigation) ?? true
            glassSidebar = try values.decodeIfPresent(Bool.self, forKey: .glassSidebar) ?? true
            glassStatusBar = try values.decodeIfPresent(Bool.self, forKey: .glassStatusBar) ?? true
            glassFileContent = try values.decodeIfPresent(Bool.self, forKey: .glassFileContent) ?? false
            theme = try values.decodeIfPresent(TraverseThemeConfiguration.self, forKey: .theme)
            // New profiles reopen by default. Existing documents, including
            // versions predating startupMode, retain their earlier opt-in rule.
            restoresSession = try values.decodeIfPresent(Bool.self, forKey: .restoresSession) ?? false
            startupMode = try values.decodeIfPresent(BrowserStartupMode.self, forKey: .startupMode) ?? (restoresSession ? .lastSession : .computer)
            startupProfileID = try values.decodeIfPresent(UUID.self, forKey: .startupProfileID)
            guard startupMode != .profile || startupProfileID != nil else {
                throw DecodingError.dataCorruptedError(forKey: .startupProfileID, in: values, debugDescription: "Missing launch profile selection")
            }
            restoresSession = startupMode == .lastSession
            autoRefreshFolders = try values.decodeIfPresent(Bool.self, forKey: .autoRefreshFolders) ?? true
            operationIndicatorPosition = try values.decodeIfPresent(OperationIndicatorPosition.self, forKey: .operationIndicatorPosition) ?? .statusBar
            showsDockProgress = try values.decodeIfPresent(Bool.self, forKey: .showsDockProgress) ?? true
            reviewsRecoveryAtStartup = try values.decodeIfPresent(Bool.self, forKey: .reviewsRecoveryAtStartup) ?? true
            autoSettleVerifiedOperations = try values.decodeIfPresent(Bool.self, forKey: .autoSettleVerifiedOperations) ?? true
            quietOperationFeedback = try values.decodeIfPresent(Bool.self, forKey: .quietOperationFeedback) ?? true
            confirmCloudTrash = try values.decodeIfPresent(Bool.self, forKey: .confirmCloudTrash) ?? false
            cloudTextOpenMode = try values.decodeIfPresent(CloudTextOpenMode.self, forKey: .cloudTextOpenMode) ?? .editable
            preferredTerminalApp = try values.decodeIfPresent(ExternalTerminalApp.self, forKey: .preferredTerminalApp) ?? .automatic
            tabSwitchesPanes = try values.decodeIfPresent(Bool.self, forKey: .tabSwitchesPanes) ?? false
            if let stored = try? values.decode([OperationReviewAcknowledgement].self, forKey: .operationReviewAcknowledgements),
               stored.count <= OperationReviewAcknowledgement.limit {
                operationReviewAcknowledgements = stored
            }
            transferMetadata = try values.decodeIfPresent(TransferMetadataPreference.self, forKey: .transferMetadata) ?? .strict
            conflictPreferences = try values.decodeIfPresent(TransferConflictPreferences.self, forKey: .conflictPreferences) ?? .init()
            showsSidebarEject = try values.decodeIfPresent(Bool.self, forKey: .showsSidebarEject) ?? false
            renamesSelectedNameOnClick = try values.decodeIfPresent(Bool.self, forKey: .renamesSelectedNameOnClick) ?? true
            showsDriveStatus = try values.decodeIfPresent(Bool.self, forKey: .showsDriveStatus) ?? false
            showsEmptyNetworkStorage = try values.decodeIfPresent(Bool.self, forKey: .showsEmptyNetworkStorage) ?? true
            expandsNetworkStorage = try values.decodeIfPresent(Bool.self, forKey: .expandsNetworkStorage) ?? true
            hiddenEjectVolumes = try values.decodeIfPresent([UUID].self, forKey: .hiddenEjectVolumes) ?? []
            guard hiddenEjectVolumes.count <= 256, Set(hiddenEjectVolumes).count == hiddenEjectVolumes.count else {
                throw DecodingError.dataCorruptedError(forKey: .hiddenEjectVolumes, in: values, debugDescription: "Invalid hidden drive preferences")
            }
            ejectNewWorkPolicy = try values.decodeIfPresent(EjectNewWorkPolicy.self, forKey: .ejectNewWorkPolicy) ?? .requireCancel
            groupedCopyPreview = try values.decodeIfPresent(Bool.self, forKey: .groupedCopyPreview) ?? false
            copyPreviewActivationReceipt = try values.decodeIfPresent(CopyPreviewActivationReceipt.self, forKey: .copyPreviewActivationReceipt)
            copyPreviewDisclosureAccepted = try values.decodeIfPresent(Bool.self, forKey: .copyPreviewDisclosureAccepted) ?? false
            viewMode = try values.decodeIfPresent(BrowserViewMode.self, forKey: .viewMode) ?? .details
            rowDensity = try values.decodeIfPresent(BrowserRowDensity.self, forKey: .rowDensity) ?? .comfortable
            showsFileExtensions = try values.decodeIfPresent(Bool.self, forKey: .showsFileExtensions) ?? true
            showsFileThumbnails = try values.decodeIfPresent(Bool.self, forKey: .showsFileThumbnails) ?? true
            showsFinderTagDots = try values.decodeIfPresent(Bool.self, forKey: .showsFinderTagDots) ?? true
            tintsTaggedFolders = try values.decodeIfPresent(Bool.self, forKey: .tintsTaggedFolders) ?? true
            showsSidebarTags = try values.decodeIfPresent(Bool.self, forKey: .showsSidebarTags) ?? true
            foldersFirst = try values.decodeIfPresent(Bool.self, forKey: .foldersFirst) ?? true
            showsModifiedColumn = try values.decodeIfPresent(Bool.self, forKey: .showsModifiedColumn) ?? true
            showsKindColumn = try values.decodeIfPresent(Bool.self, forKey: .showsKindColumn) ?? true
            showsSizeColumn = try values.decodeIfPresent(Bool.self, forKey: .showsSizeColumn) ?? true
            showsCreatedColumn = try values.decodeIfPresent(Bool.self, forKey: .showsCreatedColumn) ?? false
            showsAccessedColumn = try values.decodeIfPresent(Bool.self, forKey: .showsAccessedColumn) ?? false
            showsExtensionColumn = try values.decodeIfPresent(Bool.self, forKey: .showsExtensionColumn) ?? false
            interceptsDesktopFolderDoubleClicks = try values.decodeIfPresent(Bool.self, forKey: .interceptsDesktopFolderDoubleClicks) ?? true
        }

        static func validApplicationURL(_ url: URL) -> Bool {
            url.isFileURL && url.path.hasPrefix("/") && url.pathExtension == "app" && url.absoluteString.utf8.count <= 8192
                && !url.path.utf8.contains(0) && url.user == nil && url.password == nil && url.port == nil
                && url.query == nil && url.fragment == nil && (url.host == nil || url.host == "" || url.host == "localhost")
        }

        @MainActor init(_ settings: BrowserSettings) {
            editorPreferences = settings.editorPreferences
            initialSetupCompleted = settings.initialSetupCompleted
            editorTourCompleted = settings.editorTourCompleted
            motion = settings.motion
            privateNamesSources = settings.privateNamesSources
            privateNamesAddressSuggestions = settings.privateNamesAddressSuggestions
            privateNamesAllowFollowing = settings.privateNamesAllowFollowing
            analysisChartStyle = settings.analysisChartStyle
            analysisIncludesApplicationDataByDefault = settings.analysisIncludesApplicationDataByDefault
            analysisKeepsResults = settings.analysisKeepsResults
            analysisRefreshesChangedFolders = settings.analysisRefreshesChangedFolders
            analysisLocationChoices = settings.analysisLocationChoices
            analysisFolderPicker = settings.analysisFolderPicker
            folderSummariesEnabled = settings.folderSummariesEnabled
            folderSummaryDelay = settings.folderSummaryDelay
            driveHealthLiveUpdates = settings.driveHealthLiveUpdates
            driveHealthPrivateBetaLiveOptIn = settings.driveHealthPrivateBetaLiveOptIn
            driveHealthIntervalSeconds = settings.driveHealthIntervalSeconds
            symbolTolerantNames = settings.symbolTolerantNames
            defaultSearchScope = settings.defaultSearchScope
            addressPresentation = settings.addressPresentation
            addressSuggestionLimit = settings.addressSuggestionLimit
            ranksAddressVisits = settings.ranksAddressVisits
            addressVisitEntryLimit = settings.addressVisitEntryLimit
            addressVisitDays = settings.addressVisitDays
            diagnosticHistoryEnabled = settings.diagnosticHistoryEnabled
            appLogsEnabled = settings.appLogsEnabled
            appLogRetentionDays = settings.appLogRetentionDays
            appLogPrivacy = settings.appLogPrivacy
            includeLogsInCrashReports = settings.includeLogsInCrashReports
            crashCaptureEnabled = settings.crashCaptureEnabled
            automaticUpdateChecks = settings.automaticUpdateChecks
            publicAutomaticUpdateChecks = settings.publicAutomaticUpdateChecks
            publicLastUpdateCheck = settings.publicLastUpdateCheck
            supportReminders = settings.updateNotices
            updateInvitationSaved = settings.updateInvitationSaved
            pendingUpdateBuild = settings.pendingUpdateBuild
            showsCommandRow = settings.showsCommandRow
            showsPathBar = settings.showsPathBar
            showsTerminalButton = settings.showsTerminalButton
            showsGitControls = settings.showsGitControls
            showsGitIndexCounts = settings.showsGitIndexCounts
            showsGitFileBadges = settings.showsGitFileBadges
            externalComparisonTool = settings.externalComparisonTool
            showsHiddenFiles = settings.showsHiddenFiles
            keyboardProfile = settings.keyboardProfile
            customBehavior = settings.customBehavior
            shortcutPreferences = settings.shortcutPreferences
            appearance = settings.appearance
            paneFocus = settings.paneFocus
            navigationStyle = settings.navigationStyle
            glassNavigation = settings.glassNavigation
            glassSidebar = settings.glassSidebar
            glassStatusBar = settings.glassStatusBar
            glassFileContent = settings.glassFileContent
            theme = settings.theme
            restoresSession = settings.restoresSession
            startupMode = settings.startupMode
            newTabDestination = settings.newTabDestination
            opensArchivesInTraverse = settings.opensArchivesInTraverse
            quickCompressionFormat = settings.quickCompressionFormat
            alwaysReviewArchiveCopies = settings.alwaysReviewArchiveCopies
            asksBeforeMovingToTrash = settings.asksBeforeMovingToTrash
            cloudPreferences = settings.cloudPreferences
            trashIndicator = settings.trashIndicator
            interfaceSize = settings.interfaceSize
            previousFolderApplication = settings.previousFolderApplication
            startupProfileID = settings.startupProfileID
            autoRefreshFolders = settings.autoRefreshFolders
            operationIndicatorPosition = settings.operationIndicatorPosition
            showsDockProgress = settings.showsDockProgress
            reviewsRecoveryAtStartup = settings.reviewsRecoveryAtStartup
            autoSettleVerifiedOperations = settings.autoSettleVerifiedOperations
            quietOperationFeedback = settings.quietOperationFeedback
            confirmCloudTrash = settings.confirmCloudTrash
            cloudTextOpenMode = settings.cloudTextOpenMode
            preferredTerminalApp = settings.preferredTerminalApp
            tabSwitchesPanes = settings.tabSwitchesPanes
            operationReviewAcknowledgements = settings.operationReviewAcknowledgements
            transferMetadata = settings.transferMetadata
            conflictPreferences = settings.conflictPreferences
            showsSidebarEject = settings.showsSidebarEject
            renamesSelectedNameOnClick = settings.renamesSelectedNameOnClick
            showsDriveStatus = settings.showsDriveStatus
            showsEmptyNetworkStorage = settings.showsEmptyNetworkStorage
            expandsNetworkStorage = settings.expandsNetworkStorage
            hiddenEjectVolumes = settings.hiddenEjectVolumes
            ejectNewWorkPolicy = settings.ejectNewWorkPolicy
            groupedCopyPreview = settings.groupedCopyPreview
            copyPreviewActivationReceipt = settings.copyPreviewReceipt
            copyPreviewDisclosureAccepted = settings.copyPreviewDisclosureAccepted
            viewMode = settings.viewMode
            rowDensity = settings.rowDensity
            showsFileExtensions = settings.showsFileExtensions
            showsFileThumbnails = settings.showsFileThumbnails
            showsFinderTagDots = settings.showsFinderTagDots
            tintsTaggedFolders = settings.tintsTaggedFolders
            showsSidebarTags = settings.showsSidebarTags
            foldersFirst = settings.foldersFirst
            showsModifiedColumn = settings.showsModifiedColumn
            showsKindColumn = settings.showsKindColumn
            showsSizeColumn = settings.showsSizeColumn
            showsCreatedColumn = settings.showsCreatedColumn
            showsAccessedColumn = settings.showsAccessedColumn
            showsExtensionColumn = settings.showsExtensionColumn
            interceptsDesktopFolderDoubleClicks = settings.interceptsDesktopFolderDoubleClicks
        }
    }

    /// Startup supplies an already bounded background snapshot. Construction itself never reads preferences.
    init(persist: Bool, restoredData: Data? = nil, persistenceFile: URL? = nil) {
        if let persistenceFile { file = persistenceFile }
        else if persist, let root = AppStorageLocations.stateDirectory {
            file = root.appendingPathComponent("preferences.json")
        } else {
            file = nil
        }
        if let data = restoredData {
            guard data.count <= CopyPreviewPreferencePersistence.maximumEncodedBytes,
                  let value = try? JSONDecoder().decode(Saved.self, from: data) else {
                persistenceBlocked = true
                preferencesPersistenceStatus = "Saved settings are unavailable or from a newer version. They were preserved; changes apply only for this session."
                return
            }
            restoring = true
            editorPreferences = value.editorPreferences
            initialSetupCompleted = value.initialSetupCompleted
            editorTourCompleted = value.editorTourCompleted
            motion = value.motion
            privateNamesSources = value.privateNamesSources
            privateNamesAddressSuggestions = value.privateNamesAddressSuggestions
            privateNamesAllowFollowing = value.privateNamesAllowFollowing
            analysisChartStyle = value.analysisChartStyle
            analysisIncludesApplicationDataByDefault = value.analysisIncludesApplicationDataByDefault
            analysisKeepsResults = value.analysisKeepsResults
            analysisRefreshesChangedFolders = value.analysisRefreshesChangedFolders
            analysisLocationChoices = value.analysisLocationChoices
            analysisFolderPicker = value.analysisFolderPicker
            folderSummariesEnabled = value.folderSummariesEnabled
            folderSummaryDelay = value.folderSummaryDelay
            driveHealthLiveUpdates = value.driveHealthLiveUpdates
            driveHealthPrivateBetaLiveOptIn = value.driveHealthPrivateBetaLiveOptIn
            driveHealthIntervalSeconds = value.driveHealthIntervalSeconds
            symbolTolerantNames = value.symbolTolerantNames
            defaultSearchScope = value.defaultSearchScope
            addressPresentation = value.addressPresentation
            addressSuggestionLimit = value.addressSuggestionLimit
            ranksAddressVisits = value.ranksAddressVisits
            addressVisitEntryLimit = value.addressVisitEntryLimit
            addressVisitDays = value.addressVisitDays
            diagnosticHistoryEnabled = value.diagnosticHistoryEnabled
            appLogsEnabled = value.appLogsEnabled
            appLogRetentionDays = value.appLogRetentionDays
            appLogPrivacy = value.appLogPrivacy
            includeLogsInCrashReports = value.includeLogsInCrashReports
            crashCaptureEnabled = value.crashCaptureEnabled
            automaticUpdateChecks = value.automaticUpdateChecks
            publicAutomaticUpdateChecks = value.publicAutomaticUpdateChecks
            publicLastUpdateCheck = value.publicLastUpdateCheck
            updateNotices = value.supportReminders
            updateInvitationSaved = value.updateInvitationSaved
            pendingUpdateBuild = value.pendingUpdateBuild
            showsCommandRow = value.showsCommandRow
            showsPathBar = value.showsPathBar
            showsTerminalButton = value.showsTerminalButton
            showsGitControls = value.showsGitControls
            showsGitIndexCounts = value.showsGitIndexCounts
            showsGitFileBadges = value.showsGitFileBadges
            externalComparisonTool = value.externalComparisonTool
            showsHiddenFiles = value.showsHiddenFiles
            keyboardProfile = value.keyboardProfile
            customBehavior = value.customBehavior
            shortcutPreferences = value.shortcutPreferences
            appearance = value.appearance
            paneFocus = value.paneFocus
            syncingTheme = true
            navigationStyle = value.navigationStyle
            glassNavigation = value.glassNavigation
            glassSidebar = value.glassSidebar
            glassStatusBar = value.glassStatusBar
            glassFileContent = value.glassFileContent
            if let decodedTheme = value.theme {
                theme = decodedTheme
                syncLegacyGlassFieldsFromTheme()
            } else {
                theme = .systemNative
                syncThemeFromLegacyGlassFields()
            }
            syncingTheme = false
            restoresSession = value.restoresSession
            startupMode = value.startupMode
            newTabDestination = value.newTabDestination
            opensArchivesInTraverse = value.opensArchivesInTraverse
            quickCompressionFormat = value.quickCompressionFormat
            alwaysReviewArchiveCopies = value.alwaysReviewArchiveCopies
            asksBeforeMovingToTrash = value.asksBeforeMovingToTrash
            cloudPreferences = value.cloudPreferences.isValid ? value.cloudPreferences : CloudInteractionPreferences()
            trashIndicator = value.trashIndicator
            interfaceSize = value.interfaceSize
            previousFolderApplication = value.previousFolderApplication
            startupProfileID = value.startupProfileID
            autoRefreshFolders = value.autoRefreshFolders
            operationIndicatorPosition = value.operationIndicatorPosition
            showsDockProgress = value.showsDockProgress
            reviewsRecoveryAtStartup = value.reviewsRecoveryAtStartup
            autoSettleVerifiedOperations = value.autoSettleVerifiedOperations
            quietOperationFeedback = value.quietOperationFeedback
            confirmCloudTrash = value.confirmCloudTrash
            cloudTextOpenMode = value.cloudTextOpenMode
            preferredTerminalApp = value.preferredTerminalApp
            tabSwitchesPanes = value.tabSwitchesPanes
            operationReviewAcknowledgements = value.operationReviewAcknowledgements
            transferMetadata = value.transferMetadata
            conflictPreferences = value.conflictPreferences
            showsSidebarEject = value.showsSidebarEject
            renamesSelectedNameOnClick = value.renamesSelectedNameOnClick
            showsDriveStatus = value.showsDriveStatus
            showsEmptyNetworkStorage = value.showsEmptyNetworkStorage
            expandsNetworkStorage = value.expandsNetworkStorage
            hiddenEjectVolumes = value.hiddenEjectVolumes
            ejectNewWorkPolicy = value.ejectNewWorkPolicy
            groupedCopyPreview = value.groupedCopyPreview
            copyPreviewReceipt = value.copyPreviewActivationReceipt
            copyPreviewDisclosureAccepted = value.copyPreviewDisclosureAccepted
            viewMode = value.viewMode
            rowDensity = value.rowDensity
            showsFileExtensions = value.showsFileExtensions
            showsFileThumbnails = value.showsFileThumbnails
            showsFinderTagDots = value.showsFinderTagDots
            tintsTaggedFolders = value.tintsTaggedFolders
            showsSidebarTags = value.showsSidebarTags
            foldersFirst = value.foldersFirst
            showsModifiedColumn = value.showsModifiedColumn
            showsKindColumn = value.showsKindColumn
            showsSizeColumn = value.showsSizeColumn
            showsCreatedColumn = value.showsCreatedColumn
            showsAccessedColumn = value.showsAccessedColumn
            showsExtensionColumn = value.showsExtensionColumn
            interceptsDesktopFolderDoubleClicks = value.interceptsDesktopFolderDoubleClicks
            restoring = false
        }
        if let file {
            persistence = CopyPreviewPreferencePersistence(file: file,
                receipt: groupedCopyPreview ? copyPreviewReceipt : nil, disclosed: copyPreviewDisclosureAccepted)
        }
    }

    static func loadStored(
        from file: URL? = AppStorageLocations.stateDirectory?.appendingPathComponent("preferences.json"),
        requiringPrivateDurability: Bool = AppStorageLocations.isPortable,
        reader: PreferencesSnapshotReader = .init()
    ) async -> BrowserSettings {
        guard let file else {
            let settings = BrowserSettings(persist: false)
            settings.persistenceBlocked = true
            settings.preferencesPersistenceStatus = "Private app storage is unavailable. Changes apply only for this session."
            return settings
        }
        do {
            let lease = try ApplicationFileActivity.gate.begin()
            defer { withExtendedLifetime(lease) {} }
            let data = try await reader.read(file, requiringPrivateDurability: requiringPrivateDurability)
            return BrowserSettings(persist: true, restoredData: data, persistenceFile: file)
        } catch {
            let settings = BrowserSettings(persist: false, persistenceFile: file)
            settings.persistenceBlocked = true
            settings.preferencesPersistenceStatus = "Saved settings could not be read safely. They were preserved; changes apply only for this session."
            return settings
        }
    }

    func encodedSnapshot() throws -> Data { try JSONEncoder().encode(Saved(self)) }

    /// Completing setup persists through the existing guarded background
    /// writer. A failed save must not falsely suppress setup on the next run.
    func completeInitialSetup() async throws {
        guard !persistenceBlocked else { throw FileOperationFailure.unavailable }
        if let persistence {
            var completed = Saved(self)
            completed.initialSetupCompleted = true
            try await persistence.prepareDirectory()
            try await persistence.commit(JSONEncoder().encode(completed), receipt: copyPreviewReceipt)
        }
        // Publish completion only after the durable acknowledgement; update
        // checks must not begin while a failed setup write is still pending.
        initialSetupCompleted = true
    }

    #if DEBUG
    func drainPreferencesForVerification() async { await persistence?.drainForVerification() }
    #endif

    private func save() {
        guard !restoring, !persistenceBlocked, let data = try? encodedSnapshot() else { return }
        ApplicationDiagnostics.shared.event(.settings, .committing)
        persistence?.saveOrdinary(data)
    }

    /// Explicit startup choice acknowledges persistence; an unconfirmed write
    /// does not claim the earlier on-disk setting survived an I/O failure.
    func chooseStartup(_ mode: BrowserStartupMode, profile: UUID? = nil) async throws {
        guard !changingStartup, !persistenceBlocked, mode != .profile || profile != nil else { throw FileOperationFailure.unavailable }
        changingStartup = true; defer { changingStartup = false }
        let previous = (startupMode, startupProfileID, restoresSession)
        restoring = true
        startupProfileID = profile ?? startupProfileID; startupMode = mode; restoresSession = mode == .lastSession
        restoring = false
        guard let persistence else { return } // Explicit nonpersistent test/session profile.
        do {
            try await persistence.prepareDirectory()
            try await persistence.commit(encodedSnapshot(), receipt: copyPreviewReceipt)
        } catch {
            restoring = true; startupMode = previous.0; startupProfileID = previous.1; restoresSession = previous.2; restoring = false
            save(); throw error
        }
    }

    func acceptPrivateNamesFollowing() async throws {
        privateNamesFollowingStatus = ""
        guard !persistenceBlocked, let persistence else {
            privateNamesFollowingStatus = "Following consent could not be saved. The preference remains off."
            throw FileOperationFailure.unavailable
        }
        restoring = true; privateNamesAllowFollowing = true; restoring = false
        do {
            try await persistence.prepareDirectory()
            try await persistence.commit(encodedSnapshot(), receipt: copyPreviewReceipt)
        } catch {
            restoring = true; privateNamesAllowFollowing = false; restoring = false
            privateNamesFollowingStatus = "Following consent could not be saved. The preference remains off."
            throw error
        }
    }

    func commitCopyPreview(_ receipt: CopyPreviewActivationReceipt?) async throws {
        guard !persistenceBlocked, let persistence else { throw FileOperationFailure.unavailable }
        try await persistence.commit(encodedSnapshot(), receipt: receipt)
        restoring = true
        copyPreviewReceipt = receipt
        if receipt != nil { copyPreviewDisclosureAccepted = true }
        groupedCopyPreview = receipt != nil
        restoring = false
    }

    func prepareCopyPreviewPreferences() async throws {
        guard !persistenceBlocked, let persistence else { throw FileOperationFailure.unavailable }
        try await persistence.prepareDirectory()
    }

    func leaveCopyPreviewOffForSession(_ message: String) {
        restoring = true; groupedCopyPreview = false; restoring = false
        copyPreviewStatus = message
    }
}

/// Create the native allocation before attaching SwiftUI. The navigation and
/// selected form share this resizable host; page changes never resize the window.
@MainActor
enum BrowserSettingsWindow {
    static let contentSize = NSSize(width: 860, height: 660)

    static func make(_ settingsView: BrowserSettingsView) -> NSWindow {
        let rect = NSRect(origin: .zero, size: contentSize)
        let window = FolderDefaultSettingsWindow(contentRect: rect, folderDefaults: settingsView.folderDefaultsOwner)
        let host = InterfaceHostingController(rootView: settingsView)
        host.sizingOptions = []
        host.view.frame = rect
        window.contentViewController = host
        window.title = "Traverse Settings"
        window.isReleasedWhenClosed = false
        window.contentMinSize = .init(width: 720, height: 520)
        ToolWindowChrome.install(in: window, settings: settingsView.settings)
        return window
    }
}

struct BrowserSettingsView: View {
    private struct SearchReveal {
        let id = UUID()
        let entry: SettingsSearchCatalog.Entry
    }
    @Environment(\.interfaceScale) private var interfaceScale
    @State private var reviewsPrivateFollowing = false
    enum Page: Sendable { case general, appearance, tools, keyboard, operations, privacy, permissions }
    @ObservedObject var settings: BrowserSettings
    @State private var page: Page
    @State private var settingsSearch = ""
    @State private var restoresNavigationFocus = false
    @State private var searchSelection: SettingsSearchCatalog.Anchor?
    @State private var searchReveal: SearchReveal?
    @State private var analysisMaintenanceRunning = false
    @State private var analysisMaintenanceMessage = ""
    @State private var cacheCleanupRunning = false
    @State private var cacheCleanupMessage = ""
    @StateObject private var folderDefaultPresentation: FolderDefaultSettingsPresentation
    let folderDefaultsOwner: ApplicationFolderDefaults
    let namesOwner: ApplicationPrivateNames
    var onReviewRecovery: () -> Void
    var onCompactJournal: () -> Void
    var onPrepareHistory: () -> Void
    var onCopyPreviewChange: (Bool) -> Void
    var onManageLaunchProfiles: () -> Void
    var onShowSetup: () -> Void
    let folderAccess: FolderAccessController?
    let accessDrives: [VolumeInfo]
    var onShowConnections: (() -> Void)?
    var onAccessChanged: @MainActor () async -> Void
    @State private var startupNotice = ""
    @ObservedObject var operationCoordinator = ApplicationOperationCoordinator.shared
    let copyPreviewAvailability: CopyPreviewAvailability
    var canSelectCopyPreview: Bool { copyPreviewAvailability == .available }
#if DEBUG
    /// Actual Form lifecycle only; nil leaves the normal view unmodified.
    var onPageVisibilityForVerification: (@MainActor (Page, Bool) -> Void)? = nil
#endif

    init(settings: BrowserSettings, initialPage: Page = .general, namesOwner: ApplicationPrivateNames = .shared,
         onReviewRecovery: @escaping () -> Void = {}, onCompactJournal: @escaping () -> Void = {},
         copyPreviewAvailability: CopyPreviewAvailability = .qualificationPending,
         onPrepareHistory: @escaping () -> Void = {}, onCopyPreviewChange: @escaping (Bool) -> Void = { _ in },
         onManageLaunchProfiles: @escaping () -> Void = {}, onShowSetup: @escaping () -> Void = {},
         folderAccess: FolderAccessController? = nil, accessDrives: [VolumeInfo] = [],
         folderDefaults: ApplicationFolderDefaults = .shared,
         onShowConnections: (() -> Void)? = nil, onAccessChanged: @escaping @MainActor () async -> Void = {}) {
        self.copyPreviewAvailability = copyPreviewAvailability
        folderDefaultsOwner = folderDefaults
        self.settings = settings
        self.namesOwner = namesOwner
        _page = State(initialValue: initialPage)
        _folderDefaultPresentation = StateObject(wrappedValue: folderDefaults.makePresentation(initialGeneral: initialPage == .general))
        self.onReviewRecovery = onReviewRecovery
        self.onCompactJournal = onCompactJournal
        self.onPrepareHistory = onPrepareHistory
        self.onCopyPreviewChange = onCopyPreviewChange
        self.onManageLaunchProfiles = onManageLaunchProfiles
        self.onShowSetup = onShowSetup
        self.folderAccess = folderAccess
        self.accessDrives = accessDrives; self.onShowConnections = onShowConnections
        self.onAccessChanged = onAccessChanged
    }

    private func maintainAnalyses(forget: Bool) {
        guard !analysisMaintenanceRunning else { return }
        analysisMaintenanceRunning = true
        analysisMaintenanceMessage = "Finishing analysis work…"
        Task { @MainActor in
            let owner = ApplicationStorageAnalysis.shared
            if forget { await owner.forgetRecordedAnalyses() }
            else { await owner.repairRecordedAnalyses() }
            analysisMaintenanceMessage = owner.savedAnalysesMaintenanceMessage
            analysisMaintenanceRunning = false
        }
    }

    private func selectPage(_ next: Page) {
        guard page != next else { return }
        folderDefaultPresentation.selectGeneral(next == .general)
        page = next
    }
    private var selectedPage: Binding<Page> { Binding(get: { page }, set: { selectPage($0) }) }

    private func reveal(_ entry: SettingsSearchCatalog.Entry) {
        searchSelection = entry.id
        selectPage(entry.page)
        searchReveal = .init(entry: entry)
    }

    private func isRevealing(_ key: String) -> Bool {
        searchReveal?.entry.id == .init(page: page, key: key)
    }

    private func dismissSearch() {
        settingsSearch = ""
        searchSelection = nil
        searchReveal = nil
        restoresNavigationFocus = true
    }

    private var showsQuickCompressFormat: Bool {
        AppFeatureAvailability.policy.edition == .development || settings.quickCompressionFormat != .zip
    }

    private var searchMatches: [SettingsSearchCatalog.Entry] {
        let types = EditorOpeningSupport.additionalTypes(in: settings.editorPreferences)
        let controls = SettingsSearchCatalog.matches(settingsSearch, additionalTypes: types).filter { entry in
            switch (entry.page, entry.id.key) {
            case (.general, "Default Folder App"): folderDefaultPresentation.owner.isVisible
            case (.keyboard, "Customize These Choices"): settings.keyboardProfile != .custom
            case (.keyboard, "Reset All Custom Choices to Explorer"): settings.keyboardProfile == .custom
            case (.operations, "Quick Compress format"): showsQuickCompressFormat
            case (.permissions, "Additional access"): folderAccess != nil
            default: true
            }
        }
        return controls + SettingsSearchCatalog.shortcutMatches(settingsSearch)
    }

    private var revealedShortcut: (action: BrowserCommand, request: UUID)? {
        guard let searchReveal, let shortcut = searchReveal.entry.shortcut else { return nil }
        return (shortcut, searchReveal.id)
    }

    private func searchCommand(_ command: NativeQueryField.Key) -> Bool {
        if command == .cancel { dismissSearch(); return true }
        let results = searchMatches
        guard !results.isEmpty else { return false }
        let current = results.firstIndex { $0.id == searchSelection }
        switch command {
        case .submit: reveal(results[current ?? 0])
        case .up: searchSelection = results[max(0, (current ?? 0) - 1)].id
        case .down: searchSelection = results[min(results.count - 1, (current ?? -1) + 1)].id
        case .cancel: break
        }
        return true
    }

    @ViewBuilder
    private func observedPage<Content: View>(_ content: Content, page: Page) -> some View {
#if DEBUG
        if let observer = onPageVisibilityForVerification {
            content.scrollContentBackground(.hidden)
                .onAppear { observer(page, true) }.onDisappear { observer(page, false) }
        } else {
            content.scrollContentBackground(.hidden)
        }
#else
        content.scrollContentBackground(.hidden)
#endif
    }

    var body: some View {
        let active = !SettingsSearchCatalog.normalizedWords(settingsSearch).isEmpty
        let results = searchMatches
        let marks = SettingsSearchPresentation(matches: Set(results.map(\.id)), revealed: searchReveal?.entry)
        HStack(spacing: 0) {
            ToolNavigationSidebar(scale: interfaceScale) {
                Text("Settings").interfaceFont(.headline)
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        NativeQueryField(text: $settingsSearch, identifier: "settings-search", placeholder: "Search Settings",
                            style: .search, onCommand: searchCommand)
                            .frame(height: 27 * interfaceScale).help("Search Settings (⌘F)")
                        if !settingsSearch.isEmpty {
                            Button("Dismiss Settings Search", systemImage: "xmark", action: dismissSearch)
                                .labelStyle(.iconOnly).help("Clear search (Escape)")
                                .accessibilityIdentifier("settings-dismiss-search")
                        }
                    }.padding(.horizontal, 6)
                    if active { settingsResults(results) }
                    else { BrowserSettingsNavigation(selection: selectedPage, focusRequest: $restoresNavigationFocus, scale: interfaceScale) }
                }
            } footer: { EmptyView() }
            Divider()
            NativeToolPageHost(page: page, content: AnyView(ScrollViewReader { reader in
                VStack(alignment: .leading, spacing: 0) {
                    Text(page.title).interfaceFont(.title2.bold())
                        .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 4)
                    pageContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.settingsSearchPage, page)
                .environment(\.settingsSearchPresentation, marks)
                .task(id: searchReveal?.id) {
                    guard let searchReveal, searchReveal.entry.page == page else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    reader.scrollTo(searchReveal.entry.revealAnchor, anchor: .center)
                }
            }), motion: settings.motion)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .onChange(of: settingsSearch) { _, query in
            if query.count > 160 { settingsSearch = String(query.prefix(160)) }
            if !query.isEmpty { restoresNavigationFocus = false }
            searchSelection = nil
            searchReveal = nil
        }
        .background(FolderDefaultSettingsWindowReader { [weak folderDefaultPresentation] in
            folderDefaultPresentation?.bind($0)
        }.frame(width: 0, height: 0))
    }

    @ViewBuilder private func settingsResults(_ results: [SettingsSearchCatalog.Entry]) -> some View {
        if results.isEmpty {
            Text("No matching settings").interfaceFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(results) { result in
                            Button { reveal(result) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(matchingTitle(result.title)).interfaceFont(.callout).lineLimit(2)
                                    Text(result.page.title + " › " + result.section)
                                        .interfaceFont(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6).padding(.vertical, 4)
                                .background(searchSelection == result.id ? InterfaceAccent.color.opacity(0.16) : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("Show " + result.title)
                                .accessibilityHint(result.page.title + " settings")
                                .id(result.id)
                        }
                    }
                }
                .onChange(of: searchSelection) { _, result in if let result { reader.scrollTo(result) } }
            }
        }
    }

    private func matchingTitle(_ title: String) -> AttributedString {
        var result = AttributedString(title)
        for word in SettingsSearchCatalog.normalizedWords(settingsSearch) {
            if let match = title.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]),
               let range = Range(match, in: result) {
                result[range].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return result
    }

    @ViewBuilder private var pageContent: some View {
        switch page {
        case .tools:
            observedPage(EditorSettingsTools(settings: settings), page: .tools)
        case .general:
            observedPage(Form {
                if let coordinator = folderDefaultPresentation.owner.coordinator {
                    Section {
                        FolderDefaultSettingsCard(owner: coordinator, presentation: folderDefaultPresentation, settings: settings)
                            .settingsSearchAnchor("Default Folder App")
                    }
                }
                Section("Setup") {
                    settingButton("Personalize Traverse…", action: onShowSetup)
                    settingButton("Manage Permissions & Folder Access…") { selectPage(.permissions) }
                    Text("Revisit your look, navigation, search and update choices. Permissions has your remembered folders, drives and optional access.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Crash reports") {
                    settingToggle("Capture crashes locally on next launch", isOn: $settings.crashCaptureEnabled)
                    Text("Applies when Traverse next starts. Native capture may contain private paths and is kept only on this Mac, up to five reports within 4 MiB. Nothing is uploaded automatically. Review, redact, export or remove copies in Help → Crash Reports & Feedback.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingButton("Crash Reports & Feedback…") { ApplicationCrashReports.shared.show(settings: settings) }
                }
                Section("App logs") {
                    settingToggle("Record local operational logs", isOn: $settings.appLogsEnabled)
                    settingPicker("Auto-delete logs after", selection: $settings.appLogRetentionDays) {
                        Text("1 day").tag(1)
                        Text("3 days").tag(3)
                        Text("7 days").tag(7)
                    }
                    .disabled(!settings.appLogsEnabled)
                    settingPicker("Privacy redaction", selection: $settings.appLogPrivacy) {
                        ForEach(AppLogPrivacyMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .disabled(!settings.appLogsEnabled)
                    Text(settings.appLogPrivacy.summary)
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Include redacted recent logs in Crash Reports", isOn: $settings.includeLogsInCrashReports)
                        .disabled(!settings.appLogsEnabled)
                    Text("Logs capture actions and function traces locally to help diagnose crashes. Older files expire automatically and stay within a 16 MiB rolling cap.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        settingButton("Open App Logs…") {
                            TraverseHelpController.shared.show(.diagnostics, settings: settings, offscreen: false)
                        }
                        settingButton("Clear App Logs Now") {
                            Task { await AppLog.clearAll() }
                        }
                    }
                }
                Section("Updates") {
                    settingToggle("Show What’s New after updates", isOn: $settings.updateNotices.enabled)
                }
                Section("Window") {
                    settingToggle("Open supported archives in Traverse", isOn: $settings.opensArchivesInTraverse)
                        .help("Open ZIP and supported TAR archives for browsing. Other file types keep their usual app. Browse Archive remains available in the file menu.")
                    settingPicker("New tabs open", selection: $settings.newTabDestination) {
                        ForEach(BrowserNewTabDestination.allCases) { Text($0.title).tag($0) }
                    }
                    Text("Duplicate Tab keeps the selected tab’s folder and view. A new server tab needs a separate connection.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Click a selected filename to rename", isOn: $settings.renamesSelectedNameOnClick)
                        .help("Click the selected name, pause briefly, then type. Double-click still opens the item; dragging and selection modifiers keep their usual behavior.")
                    settingToggle("Show menus in the window title bar", isOn: $settings.showsCommandRow)
                    settingToggle("Show Open Terminal in the navigation bar", isOn: $settings.showsTerminalButton)
                        .help("Open Terminal at the current local folder.")
                    settingPicker("External terminal app", selection: $settings.preferredTerminalApp) {
                        ForEach(ExternalTerminalApp.allCases) { app in
                            Text(app.rawValue).tag(app)
                        }
                    }
                    settingToggle("Show Git tools in local repositories", isOn: $settings.showsGitControls)
                    settingToggle("Show Git index counts in the footer", isOn: $settings.showsGitIndexCounts)
                        .help("Check staged changes and conflicts for the active pane's local checkout.")
                        .disabled(!settings.showsGitControls)
                    settingToggle("Show Git badges in file lists and icons", isOn: $settings.showsGitFileBadges)
                        .help("Mark visible staged, untracked and conflicted files in the browser. Traverse reads local Git metadata for this.")
                        .disabled(!settings.showsGitControls)
                    settingPicker("Compare selected files with", selection: $settings.externalComparisonTool) {
                        ForEach(ExternalComparisonTool.allCases) { Text($0.title).tag($0) }
                    }
                    Text("Select two local files, then choose Compare Files. Automatic uses an installed supported app; the displayed file order sets left and right. Traverse does not upload or merge them.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Show Eject buttons beside external drives", isOn: $settings.showsSidebarEject)
                    settingToggle("Show quick drive controls in the status bar", isOn: $settings.showsDriveStatus)
                    let restoreEject = "Show Eject Buttons on All Drives"
                    if settings.showsSidebarEject || isRevealing(restoreEject) {
                        settingButton(restoreEject) {
                            settings.hiddenEjectVolumes = []; settings.hiddenEjectSessions = []
                        }.disabled(!settings.showsSidebarEject)
                        Text(settings.showsSidebarEject
                             ? "Control-click a drive to hide its button. Choices stay on this Mac. Some drives can remember this choice only until you quit."
                             : "Enable Eject buttons beside external drives first.")
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                    settingPicker("Start with", selection: Binding(get: { settings.startupMode }, set: { mode in
                        Task {
                            do { try await settings.chooseStartup(mode, profile: settings.startupProfileID); startupNotice = "" }
                            catch { startupNotice = "The startup choice could not be confirmed. Review it before quitting." }
                        }
                    })) {
                        Text("This Mac").tag(BrowserStartupMode.computer)
                        Text("Last session").tag(BrowserStartupMode.lastSession)
                        if settings.startupProfileID != nil { Text("Saved profile").tag(BrowserStartupMode.profile) }
                    }.disabled(settings.changingStartup)
                    settingButton("Launch Profiles…", action: onManageLaunchProfiles)
                    Text("Last session remembers current tabs and folders; switching it off removes that snapshot. Saved profiles change only when you explicitly save a layout. All locations stay on this Mac and grant no access.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    if !startupNotice.isEmpty { Text(startupNotice).interfaceFont(.caption).foregroundStyle(.secondary) }
                    Text("File, View, Go and Settings also remain available in the Mac menu bar.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Search") {
                    settingPicker("Default search sources", selection: $settings.privateNamesSources) {
                        ForEach(PrivateNameSources.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    HStack(spacing: 6) {
                        settingToggle("Suggest saved folder names in the address bar", isOn: $settings.privateNamesAddressSuggestions)
                        SettingHelpBadge(text: "Shows folders matching private nicknames or labels you have saved locally in Traverse.")
                    }
                    if settings.privateNamesAllowFollowing {
                        Toggle("Allow document following when remembering", isOn: $settings.privateNamesAllowFollowing)
                            .settingsSearchAnchor("Document following")
                    } else {
                        Button("Review document following…") { reviewsPrivateFollowing = true }
                            .settingsSearchAnchor("Document following")
                            .alert("Follow moves and saves", isPresented: $reviewsPrivateFollowing) {
                                Button("Allow for Remember") { Task { try? await settings.acceptPrivateNamesFollowing() } }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("An explicit Remember may enable a native metadata flag so saved names can follow supported moves and saves. Contents are not read. Failed Save may leave the flag enabled; Forget removes saved information without unsetting it.")
                            }
                    }
                    Text("Only explicit Remember can enable the native metadata flag. File contents are not read. Turning this off does not undo existing native flags or saved links. Names are stored locally; older backups or exports may retain them.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    if !settings.privateNamesFollowingStatus.isEmpty { Text(settings.privateNamesFollowingStatus).interfaceFont(.caption).foregroundStyle(.secondary) }
                    HStack(spacing: 6) {
                        settingToggle("Treat spaces, hyphens and underscores as equivalent", isOn: $settings.symbolTolerantNames)
                        SettingHelpBadge(text: "Lets typing 'project notes' match 'Project_Notes' or 'project-notes' in search and address suggestions.")
                    }
                    Text("Applies to filename search and folder-name suggestions. Complete-filename matching keeps symbols literal. Search uses filenames and allowed metadata; macOS owns the Spotlight index.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingButton("Open System Settings…") {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Text("In System Settings, choose Spotlight → Search Privacy to manage macOS indexing. Traverse does not rebuild or change that index.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)

                    settingPicker("Default folder scope", selection: $settings.defaultSearchScope) {
                        ForEach(BrowserDefaultSearchScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Text("Applies when opening a folder or tab. This Mac always starts with indexed search. Search runs only after Return; changing this preference keeps existing drafts and results.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Address suggestions") {
                    settingPicker("Show suggestions", selection: $settings.addressPresentation) {
                        ForEach(AddressSuggestionPresentation.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    AddressDropdownLivePreviewView(settings: settings)
                    Stepper("Dropdown limit: \(settings.addressSuggestionLimit)", value: $settings.addressSuggestionLimit, in: 3...12)
                        .settingsSearchAnchor("Dropdown limit")
                    Text("Tab fills a suggestion; Return opens the address. Paths check one folder level; bare names also use familiar locations and Spotlight's filename index. No content search or recursive scan runs while typing.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        settingToggle("Improve suggestions using folder visits", isOn: $settings.ranksAddressVisits)
                        SettingHelpBadge(text: "Learns which folders you visit frequently and moves them to the top of address bar suggestions. Stored only on this Mac.")
                    }
                    Stepper("Keep up to \(settings.addressVisitEntryLimit) folders", value: $settings.addressVisitEntryLimit, in: 10...1_000, step: 10)
                        .settingsSearchAnchor("Visit history size")
                    Stepper("Forget visits after \(settings.addressVisitDays) days", value: $settings.addressVisitDays, in: 1...365)
                        .settingsSearchAnchor("Visit history retention")
                    settingButton("Clear Visit History") { settings.directoryVisits.clear() }
                    Text("Visit history is off by default and stored only on this Mac. It contains directory paths and visit counts, never file contents. Turning it off clears saved visits; saved paths do not grant access.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    DirectoryVisitStatus(visits: settings.directoryVisits)
                }
                Section("Folder summaries and storage") {
                    settingToggle("Keep recent analyses on this Mac", isOn: $settings.analysisKeepsResults)
                    HStack {
                        settingButton("Forget Saved Analyses") { maintainAnalyses(forget: true) }
                            .accessibilityIdentifier("settings-forget-analyses")
                        settingButton("Repair Saved Analyses") { maintainAnalyses(forget: false) }
                            .accessibilityIdentifier("settings-repair-analyses")
                    }
                    .disabled(analysisMaintenanceRunning)
                    if !analysisMaintenanceMessage.isEmpty {
                        Text(analysisMaintenanceMessage).interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                    Text("Keep the two most recent analyses and reopen their charts without scanning again. Results include names, sizes and dates, never file contents. Switch off to stop keeping new results; Forget removes saved analyses. Your files are untouched.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Refresh changed folders when possible", isOn: $settings.analysisRefreshesChangedFolders)
                        .accessibilityIdentifier("settings-analysis-refresh-changes")
                    Text("Refresh checks for changes using a saved analysis when available. A full scan runs when needed. Choose Scan Every Folder in Scan options to check everything, or switch this off to always run full scans.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingPicker("Storage chart style", selection: $settings.analysisChartStyle) {
                        ForEach(StorageChartStyle.allCases, id: \.self) { style in Text(style.title).tag(style) }
                    }
                    .accessibilityIdentifier("storage-chart-style")
                    Text("Applies to Properties and Storage Analysis. Right-click or hold a chart to choose the same styles. This choice stays on this Mac and changes presentation without rescanning. Reduce Motion and Reduce Transparency are respected.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Include application data by default in explicit scans", isOn: $settings.analysisIncludesApplicationDataByDefault)
                    HStack {
                        Text("\(settings.analysisLocationChoices.count) remembered analysis locations")
                        settingButton("Clear Location Choices") { settings.clearAnalysisLocationChoices() }.disabled(settings.analysisLocationChoices.isEmpty)
                    }
                    Text("Local only. An optional folder/drive choice overrides this default at that exact path, without applying to subfolders. Saved choices contain paths, never file contents or access grants. A replacement at the same path uses that location's choice. Automatic hover summaries always use Standard. macOS access limits and private exclusions still apply.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingPicker("Analysis folder picker", selection: $settings.analysisFolderPicker) {
                        ForEach(AnalysisFolderPickerStyle.allCases) { style in Text(style.rawValue).tag(style) }
                    }
                    Text("Choose System, Explorer details or Columns for Storage Analysis. Native macOS selection remains available for granting or remembering access. Custom browsing does not grant access.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Show folder summaries on hover", isOn: $settings.folderSummariesEnabled)
                    HStack {
                        Text("Hover delay")
                        Slider(value: $settings.folderSummaryDelay, in: 0.3...5, step: 0.1)
                        Text(settings.folderSummaryDelay.formatted(.number.precision(.fractionLength(1))) + " s")
                            .monospacedDigit().frame(width: 42, alignment: .trailing)
                    }
                    .disabled(!settings.folderSummariesEnabled).settingsSearchAnchor("Hover delay")
                    settingButton("Clear Cached Folder Summaries") { ApplicationStorageAnalysis.shared.clearCachedSummaries() }
                    Text("Eligible local folders calculate automatically while you hover. A saved analysis of that exact folder can be shown with its date; it may have changed. Otherwise, recent hover results may be reused for up to 30 seconds. Summaries use names and metadata only, never file contents or cloud downloads. Protected, provider and unavailable folders can remain incomplete.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Downloads, Desktop, Documents and private/system locations currently require explicit Analyze Storage while their automatic-access support is qualified.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        settingButton("Inspect Traverse Storage…") { ApplicationStorageAnalysis.shared.showAppStorage(settings: settings) }
                            .disabled(settings.storageStateDirectory == nil)
                        settingButton(cacheCleanupRunning ? "Cleaning…" : "Clean Temporary Caches Now") {
                            cacheCleanupRunning = true
                            cacheCleanupMessage = ""
                            Task {
                                let report = await TraverseStorageMaintenance.shared.runManualCleanup()
                                await MainActor.run {
                                    cacheCleanupRunning = false
                                    if report.removedItems > 0 {
                                        cacheCleanupMessage = "Cleaned \(report.removedItems) temporary item(s) (\(report.formattedReclaimedBytes) reclaimed)."
                                    } else {
                                        cacheCleanupMessage = "No temporary caches needed cleanup."
                                    }
                                }
                            }
                        }
                        .disabled(cacheCleanupRunning)
                    }
                    if !cacheCleanupMessage.isEmpty {
                        Text(cacheCleanupMessage).interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                    Text("Shows local app state separately from macOS Spotlight, developer fixtures and recovery files stored elsewhere. This is read-only; no persistent content index is created.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Files and folders") {
                    settingToggle("Refresh open folders when their contents change", isOn: $settings.autoRefreshFolders)
                    settingToggle("Show hidden files and folders", isOn: $settings.showsHiddenFiles)
                    settingToggle("Show filename extensions", isOn: $settings.showsFileExtensions)
                    settingToggle("Show thumbnails in Icons view", isOn: $settings.showsFileThumbnails)
                    settingToggle("Folders first by default", isOn: $settings.foldersFirst)
                    Text("Properties and rename always show the complete filename.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped), page: .general)
        case .appearance:
            let customOutline = settings.paneFocus.style == .custom
            let revealsOutline = isRevealing("Outline color")
            observedPage(Form {
                Section("Experience preset") {
                    settingPicker("Experience preset", selection: Binding(
                        get: { settings.activeExperiencePreset },
                        set: { settings.applyExperiencePreset($0) }
                    )) {
                        Text("Finder").tag(BrowserExperiencePreset.finder)
                        Text("Explorer").tag(BrowserExperiencePreset.explorer)
                        if settings.activeExperiencePreset == .custom {
                            Text("Custom (Hybrid)").tag(BrowserExperiencePreset.custom)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Quickly match macOS Finder or Windows Explorer conventions, then tweak any individual option below to build your own hybrid.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Appearance") {
                    settingPicker("Theme", selection: $settings.appearance) {
                        ForEach(BrowserAppearance.allCases, id: \.self) { value in
                            Text(value.displayName).tag(value)
                        }
                    }
                    settingPicker("Surface style", selection: $settings.navigationStyle) {
                        ForEach(NavigationStyle.allCases) { Text($0.rawValue).tag($0) }
                    }
                    TraverseThemeSettingsSummaryCard(settings: settings)
                        .settingsSearchAnchor("Theme Studio")
                    Group {
                        settingToggle("Glass navigation", isOn: $settings.glassNavigation)
                        settingToggle("Glass sidebar", isOn: $settings.glassSidebar)
                        settingToggle("Glass status bar", isOn: $settings.glassStatusBar)
                        settingToggle("Glass file background", isOn: $settings.glassFileContent)
                    }
                    .disabled(settings.navigationStyle == .solid)
                    settingPicker("Address bar position", selection: $settings.showsPathBar) {
                        Text("Top (Explorer)").tag(false)
                        Text("Bottom (Finder)").tag(true)
                    }
                    .pickerStyle(.segmented)
                    AddressBarLayoutPreviewView(settings: settings)
                    Text("Places the breadcrumb address bar at the top of each pane or Finder-style along the bottom above the status bar. Option-Command-P switches layouts.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Reduce Transparency and Increase Contrast use solid surfaces.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Interface size") { InterfaceSizePicker(settings: settings).settingsSearchAnchor("Interface size") }
                Section("File list") {
                    settingPicker("Default view", selection: $settings.viewMode) {
                        ForEach(BrowserViewMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    settingPicker("Details/List row spacing", selection: $settings.rowDensity) {
                        ForEach(BrowserRowDensity.allCases) { Text($0.rawValue).tag($0) }
                    }
                    settingToggle("Show Finder color tag dots", isOn: $settings.showsFinderTagDots)
                    settingToggle("Tint folder icons with primary tag color", isOn: $settings.tintsTaggedFolders)
                    Text("Tagged folders take the color of their primary Finder tag, matching macOS Finder.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Show Tags in sidebar", isOn: $settings.showsSidebarTags)
                    settingButton("Customize Sidebar…") {
                        if let browser = NSApp.windows.compactMap({
                            ($0.contentViewController as? BrowserWorkspaceController)?.activeBrowser
                                ?? ($0.contentViewController as? BrowserViewController)
                        }).first {
                            browser.showSidebarCustomization(nil)
                        }
                    }
                    Text("Right-click a Details column heading to choose columns. The View menu offers the same choices.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Motion") {
                    settingPicker("Animations", selection: $settings.motion.mode) {
                        ForEach(BrowserMotionMode.allCases) { mode in Text(mode.title).tag(mode) }
                    }.pickerStyle(.segmented)
                    ForEach(BrowserMotionEffect.allCases) { effect in
                        Toggle(effect.rawValue, isOn: Binding(get: { settings.motion.selected(effect) }, set: {
                            var value = settings.motion; value.set($0, for: effect); settings.motion = value
                        })).disabled(settings.motion.mode == .off).settingsSearchAnchor(effect.rawValue)
                    }
                    Text("Reduced uses shorter fades and gentler movement. System Reduce Motion always takes priority. Off keeps actions and progress feedback.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Active pane") {
                    settingPicker("Focus indication", selection: $settings.paneFocus.style) {
                        ForEach(PaneFocusPreferences.Style.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    settingPicker("Outline thickness", selection: $settings.paneFocus.thickness) {
                        ForEach(1...3, id: \.self) { Text("\($0) pt").tag($0) }
                    }
                    if customOutline || revealsOutline {
                        VStack(alignment: .leading, spacing: 5) {
                            ColorPicker("Outline color", selection: Binding(get: { Color(nsColor: settings.paneFocus.color) }, set: { value in
                                guard settings.paneFocus.style == .custom, let color = NSColor(value).usingColorSpace(.sRGB) else { return }
                                var focus = settings.paneFocus
                                focus.red = color.redComponent; focus.green = color.greenComponent; focus.blue = color.blueComponent
                                settings.paneFocus = focus
                            }), supportsOpacity: false).disabled(!customOutline)
                            if !customOutline {
                                Text("Choose Custom color under Focus indication.")
                                    .interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                        }.settingsSearchAnchor("Outline color")
                    }
                    settingToggle("Show Active pane caption", isOn: $settings.paneFocus.caption)
                    Text("Shown only with multiple panes. Increase Contrast enforces a stronger outline and caption. Keyboard focus remains native.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped), page: .appearance)
        case .keyboard:

            observedPage(Form {
                Section("File-browser keyboard") {
                    settingPicker("Preset", selection: $settings.keyboardProfile) {
                        ForEach(KeyboardProfile.allCases) { Text($0.rawValue).tag($0) }
                    }
                    settingPicker("Return", selection: Binding(get: { settings.behavior.returnAction }, set: { value in settings.updateCustomBehavior { $0.returnAction = value } })) {
                        ForEach(BrowserReturnAction.allCases) { Text($0.rawValue).tag($0) }
                    }
                    settingToggle("Backspace goes back", isOn: Binding(get: { settings.behavior.backspaceGoesBack }, set: { value in settings.updateCustomBehavior { $0.backspaceGoesBack = value } }))
                    settingToggle("Control shortcut aliases", isOn: Binding(get: { settings.behavior.controlAliasesEnabled }, set: { value in settings.updateCustomBehavior { $0.controlAliasesEnabled = value } }))
                        .help("Use Control shortcuts, Control-click to add to a selection and Control-drag to copy in file listings. Text fields keep their usual editing behavior.")
                    settingToggle("Explorer function keys and Delete", isOn: Binding(get: { settings.behavior.explorerFunctionKeysEnabled }, set: { value in settings.updateCustomBehavior { $0.explorerFunctionKeysEnabled = value } }))
                    settingToggle("Use Tab key to switch between split panes", isOn: $settings.tabSwitchesPanes)
                    if settings.keyboardProfile == .custom {
                        Menu("Reset an Action to Explorer") {
                            Button("Return") { settings.updateCustomBehavior { $0.returnAction = BrowserBehaviorPreferences.explorer.returnAction } }
                            Button("Backspace") { settings.updateCustomBehavior { $0.backspaceGoesBack = true } }
                            Button("Control aliases") { settings.updateCustomBehavior { $0.controlAliasesEnabled = true } }
                            Button("Function keys and Delete") { settings.updateCustomBehavior { $0.explorerFunctionKeysEnabled = true } }
                        }
                        settingButton("Reset All Custom Choices to Explorer") { settings.resetCustomBehavior() }
                    }
                    Text("Effective Return: " + settings.behavior.returnAction.rawValue + ". Backspace: " + (settings.behavior.backspaceGoesBack ? "Back." : "native behavior."))
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Control aliases cover browser tabs, navigation and file commands. Explorer keys are F2 Rename, F4 Address, F5 Refresh, F6 Focus and Delete to Trash. Space opens Quick Look in every preset.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Command shortcuts remain available. Text fields, rename and input methods retain native editing keys and text Undo. These choices apply only inside Traverse.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    if !settings.keyboardConfigurationStatus.isEmpty {
                        Text(settings.keyboardConfigurationStatus).interfaceFont(.caption).foregroundStyle(InterfaceStatusTone.error.textColor)
                    }
                    if !settings.preferencesPersistenceStatus.isEmpty {
                        Text(settings.preferencesPersistenceStatus).interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Custom shortcuts") {
                    BrowserShortcutEditor(settings: settings, revealed: revealedShortcut)
                        .settingsSearchAnchor(SettingsSearchCatalog.shortcutEditorKey)
                }
            }
            .formStyle(.grouped), page: .keyboard)
        case .operations:

            observedPage(Form {
                Section("Trash") {
                    settingToggle("Ask before moving items to Trash", isOn: $settings.asksBeforeMovingToTrash)
                    Text("When off, selected local items move to Trash immediately. Supported moves can be undone.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    if TrashIndicator.isAvailable {
                        TrashIndicatorSettings(value: settings.trashIndicator, apply: settings.updateTrashIndicator)
                    }
                }
                Section("Cloud & Connections") {
                    settingToggle("Ask before uploading or copying to cloud storage",
                                  isOn: $settings.cloudPreferences.globalDefaults.confirmAdditiveUploads)
                    Text("When off, drag-and-drop and pasted uploads start immediately with their original names. Override per connection for sensitive drives.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Confirm before replacing conflicting cloud files",
                                  isOn: $settings.cloudPreferences.globalDefaults.confirmOverwritesAndConflicts)
                    settingToggle("Confirm before permanently deleting cloud items",
                                  isOn: $settings.cloudPreferences.globalDefaults.confirmPermanentDeletions)
                    settingToggle("Ask before moving cloud files to Trash", isOn: $settings.confirmCloudTrash)
                    Text("When off, recoverable Trash moves on Cloud drives run immediately like Finder. Permanent deletes and non-recoverable server deletes always ask for confirmation.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingPicker("Cloud text files on double-click", selection: $settings.cloudTextOpenMode) {
                        ForEach(CloudTextOpenMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    settingToggle("Automatically refresh cloud sign-ins in the background",
                                  isOn: $settings.cloudPreferences.globalDefaults.autoRefreshSessions)
                    if !settings.cloudPreferences.sortedOverrides.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Per-connection overrides")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            ForEach(settings.cloudPreferences.sortedOverrides) { override in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(override.displayName)
                                        Text(override.policy.confirmAdditiveUploads
                                             ? "Sensitive · Confirms uploads & modifications"
                                             : "Custom · Immediate uploads")
                                            .interfaceFont(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Reset to Global") {
                                        settings.cloudPreferences.removeOverride(for: override.connectionKey)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                Section("Copy and cross-volume Move") {
                    if canSelectCopyPreview {
                        settingToggle("Preview faster Copy", isOn: Binding(get: { settings.groupedCopyPreview }, set: { onCopyPreviewChange($0) }))
                            .disabled(!settings.canPersistCopyPreview
                                || operationCoordinator.copyPreviewOwner != nil || operationCoordinator.copyPreviewTask != nil)
                            .accessibilityIdentifier("copy-execution-preview")
                        Text("Applies to later eligible Copy jobs. Each job captures this choice; turning it off keeps Undo and recovery available.")
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                        if !settings.copyPreviewStatus.isEmpty {
                            Text(settings.copyPreviewStatus).interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        if operationCoordinator.copyPreviewOwner != nil, operationCoordinator.copyPreviewTask != nil,
                           !operationCoordinator.isPreparingOperationHistory {
                            Button(operationCoordinator.copyPreviewStopRequested ? "Stopping Setup…" : "Cancel Setup") {
                                operationCoordinator.cancelCopyPreviewSetup(settings: settings)
                            }
                            .disabled(operationCoordinator.copyPreviewStopRequested)
                        }
                        if !settings.canPersistCopyPreview {
                            Text("Preview needs writable saved preferences. Existing saved settings were preserved.")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        Text("Preview eligibility: 16–1,024 regular files with unused names on the two qualified local APFS volumes, up to 64 MiB per file and 128 MiB per job. Other jobs use standard Copy.")
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                    settingPicker("Metadata", selection: $settings.transferMetadata) {
                        ForEach(TransferMetadataPreference.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Text("Strict preservation is the default. Native owner/group allows macOS ownership differences; file data, permissions, ACLs and other supported metadata must still match. Both verify recorded native security metadata. Same-volume moves keep the original object.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Use Paste with Options for a single transfer. Incompatible metadata stops the operation; the app never silently changes modes.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Changing owner/group can change who existing permissions apply to. This mode does not inherit new permissions or ACLs.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Archives") {
                    if showsQuickCompressFormat {
                        settingPicker("Quick Compress format", selection: $settings.quickCompressionFormat) {
                            ForEach(ArchiveCreationFormat.allCases.filter {
                                $0 != .tarXZ || $0.availableForQuickAction || $0 == settings.quickCompressionFormat
                            }, id: \.self) { format in
                                Text(format.displayName).tag(format).disabled(!format.availableForQuickAction)
                            }
                        }
                        Text("Quick Compress uses the chosen format with its standard compression setting. Compress… keeps the full options for each job.")
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                        if !settings.quickCompressionFormat.availableForQuickAction {
                            Text("The saved \(settings.quickCompressionFormat.displayName) quick format is unavailable in this edition. Choose an available format here; Compress… remains available.")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    settingToggle("Always review archive copies", isOn: $settings.alwaysReviewArchiveCopies)
                    Text("Paste or drag one file or folder directly into its destination. Existing names and selections that need a new containing folder still open a review. Extract… always opens a review.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Existing names") {
                    settingPicker("Files", selection: $settings.conflictPreferences.files) {
                        ForEach(TransferConflictDefault.allCases) { Text($0.title).tag($0) }
                    }
                    settingPicker("Folders", selection: $settings.conflictPreferences.folders) {
                        ForEach(TransferConflictDefault.allCases) { Text($0.title).tag($0) }
                    }
                    Text("Skip and Keep Both apply automatically to matching ordinary items. Packages, links and type differences still ask. Replace and Merge always need an explicit choice. Each queued job keeps the settings captured when added.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Drives") {
                    settingPicker("While eject is waiting", selection: $settings.ejectNewWorkPolicy) {
                        ForEach(EjectNewWorkPolicy.allCases) { Text($0.title).tag($0) }
                    }
                    Text("Applies to each new eject request. Already accepted transfers finish first. New work can never cancel a request already submitted to macOS.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Progress") {
                    settingPicker("Progress indicator", selection: $settings.operationIndicatorPosition) {
                        ForEach(OperationIndicatorPosition.allCases) { Text($0.rawValue).tag($0) }
                    }
                    settingToggle("Show phase progress in the Dock", isOn: $settings.showsDockProgress)
                    Text("Percentages describe the named phase. Hover for a summary or click the ring to keep details and Stop inside the window. Copy speed measures logical bytes transferred.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Section("Recovery and retention") {
                    settingToggle("Show in-window recovery attention", isOn: $settings.reviewsRecoveryAtStartup)
                    Text("Interrupted work stays available in Operation Recovery. Startup never opens a review dialog or resumes operations automatically.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Automatically settle verified operations in background", isOn: $settings.autoSettleVerifiedOperations)
                    Text("Silently checks interrupted operations read-only and records confirmed results in History and App Logs. Ambiguous or unfinished items always stay available for manual review.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingToggle("Keep routine cancellations and refusals in the status bar", isOn: $settings.quietOperationFeedback)
                    Text("Shows clean stops and pre-change refusals in the window footer instead of opening a modal alert. Partial transfers, permission prompts, and uncertain results always open for review.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingButton("Review Recovery Backups…", action: onReviewRecovery)
                    settingButton("Prepare History for Review…", action: onPrepareHistory)
                        .disabled(operationCoordinator.copyPreviewOwner != nil)
                    Text(OrdinaryNativeTrashFeature.available
                         ? "Review an operation before moving verified recovery copies to Trash. Cleanup ends Undo and rollback for the entire operation. Changed or unproven staging remains protected."
                         : "Recovery cleanup is paused for this beta to keep macOS file protection intact. Your recovery copies and history remain available for review.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    settingButton("Compact Journal Metadata", action: onCompactJournal)
                    Text("Compaction reduces old progress history without removing recovery backups or their current records.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    if !settings.recoveryMaintenanceStatus.isEmpty {
                        Text(settings.recoveryMaintenanceStatus).interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                    if operationCoordinator.isPreparingOperationHistory {
                        Button(operationCoordinator.copyPreviewStopRequested ? "Stopping…" : "Cancel History Preparation") {
                            operationCoordinator.cancelCopyPreviewSetup(settings: settings)
                        }.disabled(operationCoordinator.copyPreviewStopRequested)
                    }
                }
            }
            .formStyle(.grouped), page: .operations)
        case .privacy:

            observedPage(PrivateNamesPrivacyView(owner: namesOwner, settings: settings), page: .privacy)
        case .permissions:

            observedPage(Form {
                if TraverseAccessPolicy.current == .localUser {
                    Section("Standard folders") { StandardFolderAccessView() }
                }
                if let folderAccess {
                    Section("Folders and drives") {
                        FolderAccessManagementView(access: folderAccess, drives: accessDrives, changed: onAccessChanged)
                            .settingsSearchAnchor("Folders and drives")
                    }
                    Section("Additional access") {
                        TraversePermissionChecklist(access: folderAccess, showConnections: onShowConnections, motion: settings.motion)
                            .settingsSearchAnchor("Additional access")
                    }
                } else {
                    Section("Folders and drives") {
                        Text("Open Permissions from an Explorer window to choose the folders and drives you want to use.")
                            .settingsSearchAnchor("Folders and drives")
                    }
                }
            }.formStyle(.grouped), page: .permissions)
        }
    }
}

private struct DirectoryVisitStatus: View {
    @ObservedObject var visits: BrowserDirectoryVisits
    var body: some View {
        if !visits.status.isEmpty { Text(visits.status).interfaceFont(.caption).foregroundStyle(.secondary) }
    }
}
