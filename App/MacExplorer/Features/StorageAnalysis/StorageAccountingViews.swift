import AppKit
@_spi(ApplicationOwnership) import DiskImages
import Combine
import Darwin
import ExplorerCore
import Foundation
import SwiftUI
@_spi(ApplicationOwnership) import LocalStorage
@_spi(ApplicationOwnership) import StorageAnalysis


struct StorageAccountingView: View {
    let bytes: AnalysisByteSubtotals
    let regularFiles: UInt64
    var body: some View {
        DisclosureGroup("Storage accounting") {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(AnalysisByteMetric.allCases, id: \.self) { metric in
                    HStack {
                        Text(title(metric))
                        Spacer()
                        Text(storageMetricText(bytes[metric], files: regularFiles)).monospacedDigit()
                    }.interfaceFont(.caption)
                    let value = bytes[metric]
                    if value.notReturnedCount > 0 || value.failedCount > 0 || value.overflowed {
                        Text("\(value.notReturnedCount) missing · \(value.failedCount) unavailable" + (value.overflowed ? " · total overflowed" : ""))
                            .interfaceFont(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("These are observed regular-file names. Hard links, APFS clones, compression and sparse files mean logical size and allocated bytes differ. Allocated bytes are not exclusive or reclaimable space. Native volume usage also includes storage this scan cannot attribute; no unknown-byte estimate is invented.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }.padding(.top, 4)
        }.interfaceFont(.callout)
    }
    func title(_ metric: AnalysisByteMetric) -> String {
        switch metric {
        case .dataLogical: "Logical file data"
        case .allForkLogical: "Logical data + resource forks"
        case .dataAllocated: "Allocated file data"
        case .allForkAllocated: "Allocated data + resource forks"
        }
    }
}

func storageMetricText(_ subtotal: AnalysisMetricSubtotal, files: UInt64) -> String {
    guard let value = subtotal.knownBytes, !subtotal.overflowed else { return "Unavailable" }
    let missing = subtotal.notReturnedCount + subtotal.failedCount
    if files > 0, missing >= files { return "Unknown" }
    let text = storageByteText(value)
    return missing > 0 ? "Known " + text : text
}

private func storageByteText(_ value: UInt64) -> String {
    value > UInt64(Int64.max) ? "\(value) bytes" : FileSizeText.string(Int64(value))
}

/// Shared read-only projection. Drill-down queries the existing catalog only.
struct StorageAttributionView: View {
    enum Group: String, CaseIterable { case fileTypes = "File Types", roles = "Purpose", layouts = "App Libraries", projects = "Projects", folders = "Folders" }
    struct Slice {
        let title: String
        let explanation: String
        let bytes: AnalysisByteSubtotals
        let files: UInt64
        let target: StoredAnalysisDrillTarget?
        var purposeTarget: StoredPurposeJourneyTarget? = nil
        var location: StoredPurposeLocation? = nil
    }
    let report: AnalysisAttributionReport
    var compact = false
    var overview = false
    @ObservedObject var drill: StorageBreakdownChartModel
    @ObservedObject private var chartAppearance = StorageChartIntegration.appearance
    var folderRootTitle: String
    var onOpenFullAnalysis: (() -> Void)? = nil
    var onNavigation: (() -> Void)? = nil
    var onRankLargestFiles: ((AnalysisFileType, AnalysisLargestFileMetric) -> Void)? = nil
    var onRankFolderFiles: ((UInt64, AnalysisLargestFileMetric) -> Void)? = nil
    var onRankPurposeFolder: ((StorageBreakdownChartModel.PurposeLocationSelection, AnalysisLargestFileMetric) -> Void)? = nil
    var rankableOverviewTypes: [AnalysisFileType] = []
    var onRankOverviewType: ((AnalysisFileType, AnalysisLargestFileMetric) -> Void)? = nil
    @State private var chosenGroup: Group?
    @State private var allocated = false
    @State private var showsSizeMap = false
    @State private var showsOtherExplanation = false
    @State private var projectFacet = StoredAnalysisFacet.storageRoles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var metric: AnalysisByteMetric { allocated ? .allForkAllocated : .dataLogical }
    var group: Group {
        if let chosenGroup { return chosenGroup }
        #if DEBUG
        if StorageChartIntegration.startAtFileTypesForQualification { return .fileTypes }
        if StorageChartIntegration.startAtStorageRolesForQualification { return .roles }
        #endif
        return overview || !StoragePurposeJourneyFeature.isEnabled ? .fileTypes : .roles
    }
    var displayGroup: Group { report.isProvisional ? .fileTypes : group }
    var baseRows: [Slice] {
        let values: [AnalysisAttributionSlice]
        switch displayGroup {
        case .fileTypes, .folders: values = report.fileTypes
        case .roles: values = report.categories
        case .projects: values = report.projects
        case .layouts: values = drill.applicationLayouts?.attributionSlices(scopeName: folderRootTitle) ?? []
        }
        return values.filter { $0.files > 0 }.map {
            Slice(title: $0.title, explanation: $0.explanation, bytes: $0.bytes, files: $0.files, target: $0.storedTarget,
                purposeTarget: drill.canUsePurposeJourney && $0.storedTarget != .steamLibraries ? $0.purposeTarget : nil)
        }.sorted {
            let a = $0.bytes[metric].knownBytes ?? 0, b = $1.bytes[metric].knownBytes ?? 0
            return a == b ? $0.title < $1.title : a > b
        }
    }
    func slices(_ breakdown: StoredAnalysisBreakdown) -> [Slice] {
        var values = breakdown.rows.filter { $0.value.counts.regularFiles > 0 }.map {
            Slice(title: $0.title, explanation: $0.explanation, bytes: $0.value.bytes, files: $0.value.counts.regularFiles,
                  target: $0.folder.map { breakdown.target(for: $0) })
        }
        if breakdown.remainder.counts.regularFiles > 0 {
            values.append(.init(title: "Other folders", explanation: "Remaining observed folders. Explore the folder table for individual totals.",
                                bytes: breakdown.remainder.bytes, files: breakdown.remainder.counts.regularFiles, target: nil))
        }
        return values
    }
    func slices(_ level: StorageBreakdownChartModel.Level) -> [Slice] {
        if let projects = level.purposeProjects {
            return projects.slices(scopeName: folderRootTitle).map {
                Slice(title: $0.title, explanation: $0.explanation, bytes: $0.bytes, files: $0.files, target: nil, purposeTarget: $0.purposeTarget)
            }
        }
        if let locations = level.purposeLocations {
            var values = drill.visiblePurposeLocations.map {
                Slice(title: $0.title(scopeName: folderRootTitle), explanation: $0.recordedPath(scopeName: folderRootTitle)
                    + ($0.matchesWholeRecordedLocation ? ". Select to review this whole recorded location." : ". Includes other purposes; the matching portion cannot authorize moving the whole folder."),
                    bytes: $0.matchingValue.bytes, files: $0.matchingValue.counts.regularFiles, target: nil, location: $0)
            }
            if locations.remainder.counts.regularFiles > 0 {
                values.append(.init(title: "Other locations", explanation: "Remaining matching locations are included in this total. Scan a smaller project folder to inspect them individually.",
                    bytes: locations.remainder.bytes, files: locations.remainder.counts.regularFiles, target: nil))
            }
            return values
        }
        guard let composition = level.composition else { return slices(level.value) }
        return composition.slices(projectFacet).map {
            Slice(title: $0.title, explanation: $0.explanation, bytes: $0.bytes, files: $0.files, target: nil)
        }.sorted { ($0.bytes[metric].knownBytes ?? 0) > ($1.bytes[metric].knownBytes ?? 0) }
    }
    var rows: [Slice] { report.isProvisional ? baseRows : drill.current.map(slices) ?? baseRows }
    var overviewTypes: [AnalysisFileType] {
        guard overview, displayGroup == .fileTypes, !report.isProvisional, drill.levels.isEmpty else { return [] }
        return baseRows.compactMap { row in
            guard case .filtered(folder: 0, facet: .fileTypes, key: let key)? = row.target,
                  let type = Int(exactly: key).flatMap(AnalysisFileType.init(rawValue:)), rankableOverviewTypes.contains(type)
            else { return nil }
            return type
        }
    }
    var backEnabled: Bool { !drill.levels.isEmpty && (group != .folders || drill.levels.count > 1) }
    var emptyChartMessage: String {
        if !report.hasLayoutAttribution && (displayGroup == .roles || displayGroup == .projects) {
            return "Layout attribution was not completed. File Types and stored folder totals remain available."
        }
        if drill.loading {
            switch displayGroup {
            case .folders: return "Reading stored folder totals…"
            case .layouts: return "Reading stored app library totals…"
            default: return "Reading stored breakdown…"
            }
        }
        if !drill.message.isEmpty { return drill.message }
        if drill.hasConfirmedPurposeChanges && drill.current?.purposeLocations != nil {
            return "Shown locations were moved since this scan. Scan again to update the recorded totals."
        }
        return "No regular-file bytes were observed."
    }
    func selectGroup(_ value: Group) {
        guard !report.isProvisional, value != group else { return }
        onNavigation?()
        drill.reset(); drill.setMetric(metric)
        if value == .folders { drill.openRootFolder(title: folderRootTitle) }
        if value == .layouts { drill.loadApplicationLayouts() }
        chosenGroup = value
    }
    func open(_ row: Slice) {
        guard !report.isProvisional, !drill.loading, !drill.locationActionRunning else { return }
        onNavigation?()
        if let location = row.location { drill.selectPurposeLocation(location.id); return }
        drill.setMetric(metric)
        if let purpose = row.purposeTarget { drill.openPurpose(purpose, title: row.title); return }
        guard let target = row.target else { return }
        if displayGroup == .projects && drill.levels.isEmpty { drill.openProject(target, title: row.title) }
        else { drill.open(target, title: row.title) }
    }
    func sliceID(_ row: Slice, _ index: Int) -> String {
        if let purpose = row.purposeTarget { return StorageChartIntegration.key(purpose) }
        if let location = row.location { return "purpose-location-\(location.id)" }
        return row.target.map(StorageChartIntegration.key) ?? "static-\(index)"
    }
    func chartFrame(_ values: [Slice], id: String, title: String) -> StorageChartFrame {
        .init(id: id, title: title, slices: values.enumerated().map { index, row in
            .init(id: sliceID(row, index), title: row.title, amount: storageMetricText(row.bytes[metric], files: row.files),
                bytes: row.bytes[metric].overflowed ? nil : row.bytes[metric].knownBytes,
                canOpen: (row.target != nil || row.purposeTarget != nil || row.location != nil) && drill.canBrowse && !drill.loading && !drill.locationActionRunning && !report.isProvisional,
                tint: .init(red: 0.5, green: 0.5, blue: 0.5))
        })
    }
    var dimensionalFrames: [StorageChartFrame] {
        let root = "root-\(drill.scopeIdentity?.uuidString ?? "provisional")-\(displayGroup.rawValue)-\(allocated)"
        var frames = displayGroup == .folders && !report.isProvisional ? []
            : [chartFrame(baseRows, id: root, title: displayGroup.rawValue)]
        if !report.isProvisional {
            frames += drill.levels.map { level in
                let key = level.purposeTarget.map(StorageChartIntegration.key) ?? level.target.map(StorageChartIntegration.key) ?? level.id.uuidString
                return chartFrame(slices(level), id: key, title: level.title)
            }
        }
        return StorageChartIntegration.colored(frames)
    }
    func returnToFrame(_ index: Int) {
        onNavigation?()
        drill.returnToLevelCount(displayGroup == .folders ? index + 1 : index)
    }
    func openNativeSlice(_ index: Int, frames: [StorageChartFrame]) {
        guard let current = frames.last, current.slices.indices.contains(index),
              let row = rows.enumerated().first(where: { sliceID($0.element, $0.offset) == current.slices[index].id })?.element else { return }
        open(row)
    }
    func explanation(for slice: StorageChartSlice) -> String {
        rows.enumerated().first { sliceID($0.element, $0.offset) == slice.id }?.element.explanation
            ?? "Remaining observed groups; individual totals are available in the full folder table."
    }
    var nativeBreadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
              if displayGroup == .folders && drill.levels.count == 1 {
                Text(folderRootTitle).fontWeight(.semibold)
              } else {
                Button(displayGroup == .folders ? folderRootTitle : displayGroup.rawValue) { returnToFrame(0) }.buttonStyle(.plain)
                ForEach(Array(drill.levels.dropLast().enumerated()), id: \.element.id) { index, level in
                    if displayGroup != .folders || index > 0 {
                        Image(systemName: "chevron.right").interfaceFont(.caption2).foregroundStyle(.secondary)
                        Button(level.title) { onNavigation?(); drill.returnToLevelCount(index + 1) }.buttonStyle(.plain)
                    }
                }
                Image(systemName: "chevron.right").interfaceFont(.caption2).foregroundStyle(.secondary)
                Text(drill.current?.title ?? "").fontWeight(.semibold)
              }
            }.lineLimit(1)
        }.scrollIndicators(.hidden).interfaceFont(.caption)
    }
    var sizePicker: some View {
        Picker("Size", selection: $allocated) { Text("File size").tag(false); Text("On disk").tag(true) }.frame(maxWidth: 210)
            .help("File size counts file data. On disk shows reported allocation, including resource forks. Shared blocks, hard links and snapshots mean neither is space guaranteed to be freed by deletion.")
    }
    /// Navigation controls and query details live beside the chart, so revealing
    /// a breadcrumb cannot move the chart under the pointer.
    @ViewBuilder private func breakdownContext(chartReady: Bool) -> some View {
        if !report.isProvisional, displayGroup == .projects {
            Text(drill.levels.isEmpty ? "Recognized project roots" : drill.current?.composition != nil ? "Project composition" : "Recorded folders within this project")
                .interfaceFont(.callout.weight(.medium))
            Text("Select a project to see what’s inside.").interfaceFont(.caption).foregroundStyle(.secondary)
                .help("Projects are recognized from marker names. Nested projects keep their own totals. Folder browsing is available separately.")
            if drill.current?.composition != nil {
                HStack {
                    Picker("Within project", selection: $projectFacet) {
                        Text("Purpose").tag(StoredAnalysisFacet.storageRoles)
                        Text("File Types").tag(StoredAnalysisFacet.fileTypes)
                    }.pickerStyle(.menu).fixedSize()
                    Spacer(minLength: 8)
                    Button("Browse Recorded Folders…") { onNavigation?(); drill.browseRecordedProjectFolders() }.disabled(drill.loading)
                }
            }
        }
        if drill.current?.purposeProjects != nil {
            Text("Inside project").interfaceFont(.callout.weight(.medium))
                .help("These are the selected purpose’s files inside recognized project folders. Shared and outside-project locations stay separate. This does not establish ownership or active use.")
        } else if drill.current?.purposeLocations != nil {
            Text("Matching locations").interfaceFont(.callout.weight(.medium))
            Text("Choose one location to inspect. Folder browsing stays separate.").interfaceFont(.caption).foregroundStyle(.secondary)
        }
        if !report.isProvisional, let level = drill.current {
            HStack(spacing: 8) {
                Button { onNavigation?(); drill.back() } label: { Image(systemName: "chevron.left") }.disabled(!backEnabled).help("Previous breakdown")
                nativeBreadcrumbs
                Spacer()
                Text(storageMetricText(level.value.value.bytes[metric], files: level.value.value.counts.regularFiles))
                    .interfaceFont(.caption).monospacedDigit()
            }
        }
        if overview, drill.offersOpenCurrentFolder {
            Button("Open Folder in Traverse") { drill.openCurrentFolder() }
                .disabled(drill.loading || drill.locationActionRunning)
                .accessibilityIdentifier("storage-open-chart-folder")
        }
        let types = overviewTypes
        if let onRankOverviewType, !types.isEmpty {
            Menu("Largest by Type") {
                ForEach(types, id: \.self) { type in
                    Button(type.title) { onRankOverviewType(type, allocated ? .allocated : .logical) }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .disabled(drill.loading || drill.locationActionRunning)
            .accessibilityIdentifier("analysis-largest-by-type")
        }
        if let onRankLargestFiles, case .filtered(folder: 0, facet: .fileTypes, key: let key)? = drill.current?.target,
           let type = Int(exactly: key).flatMap(AnalysisFileType.init(rawValue:)) {
            Button("Show Largest Files") { onRankLargestFiles(type, allocated ? .allocated : .logical) }
                .disabled(drill.loading || drill.locationActionRunning)
                .accessibilityIdentifier("analysis-largest-from-chart")
        }
        if let onRankFolderFiles, case .folder(let folder)? = drill.current?.target, folder != 0 {
            Button("Largest Files in This Folder") { onRankFolderFiles(folder, allocated ? .allocated : .logical) }
                .disabled(drill.loading || drill.locationActionRunning)
                .accessibilityIdentifier("analysis-largest-folder-from-chart")
        }
        if !drill.message.isEmpty && chartReady { Text(drill.message).interfaceFont(.caption).foregroundStyle(.secondary) }
        if drill.canExplainOther {
            Button("Why are these files Other?") { showsOtherExplanation = true; drill.explainOther() }
                .disabled(drill.loading).help("Explain filename patterns and storage roles using this scan; no rescan or file-content reads.")
                .accessibilityIdentifier("storage-explain-other")
                .popover(isPresented: $showsOtherExplanation, arrowEdge: .top) {
                    if let explanation = drill.current?.otherExplanation {
                        StorageOtherExplanationView(value: explanation, metric: metric).padding(10).frame(width: compact ? 360 : 420)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            if drill.loading { ProgressView("Reading stored explanation…").controlSize(.small) }
                            else { Text(drill.message.isEmpty ? "This explanation is unavailable. Select Other again." : drill.message).interfaceFont(.callout) }
                            Text("No new scan or file-content reads.").interfaceFont(.caption).foregroundStyle(.secondary)
                        }.padding(18).frame(width: 300, alignment: .leading)
                    }
                }
        }
    }
    var body: some View {
        let frames = dimensionalFrames
        let missingLayout = !report.hasLayoutAttribution && (displayGroup == .roles || displayGroup == .projects)
        let chartReady = !missingLayout && !rows.isEmpty && !frames.isEmpty && frames.last?.slices.isEmpty == false
        let presentedFrames = chartReady ? frames : []
        let chartHeight: CGFloat = compact || overview ? 220 : 300
        let showsMap = overview && showsSizeMap && !report.isProvisional
        let content = VStack(alignment: .leading, spacing: 10) {
            if report.isProvisional {
                Text("Counted so far").interfaceFont(.callout.weight(.semibold))
            }
            HStack {
              Picker("Group", selection: Binding(get: { displayGroup }, set: { selectGroup($0) })) {
                ForEach(Group.allCases.filter { ($0 != .folders || drill.canBrowse) && ($0 != .layouts || drill.canShowApplicationLayouts) }, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu).fixedSize(horizontal: true, vertical: false).disabled(report.isProvisional)
                .help(report.isProvisional ? "More views and folder details become available when scanning finishes." : "File Types groups by filename. Purpose and App Libraries use known folder layouts. Projects opens each recognized project’s own composition. These are clues, not a cleanup recommendation.")
              if overview {
                  Spacer()
                  DelayedActivityIndicator(active: drill.loading && chartReady, label: "Loading stored totals")
                  if !report.isProvisional {
                      Picker("Chart view", selection: $showsSizeMap) {
                          Text("Ring").tag(false)
                          Text("Map").tag(true)
                      }.pickerStyle(.segmented).labelsHidden().frame(width: 138)
                          .accessibilityIdentifier("storage-chart-view")
                          .help("Use rectangles or a ring to compare observed sizes.")
                  }
                  sizePicker
              }
            }
            if !overview { HStack {
                sizePicker
                Spacer()
                DelayedActivityIndicator(active: drill.loading && chartReady, label: "Loading stored totals")
            } }
            HStack(alignment: .top, spacing: 18) {
                    ZStack {
                        if showsMap {
                            if let frame = presentedFrames.last {
                                StorageTileMap(slices: frame.slices, onOpen: { openNativeSlice($0, frames: frames) })
                            }
                        } else {
                            StorageDimensionalChart(frames: presentedFrames, scopeIdentity: drill.scopeIdentity, style: chartAppearance.style,
                                interactive: chartReady && !report.isProvisional && !drill.loading,
                                reduceMotion: reduceMotion || !chartAppearance.motion.allows(.charts),
                                reduceTransparency: reduceTransparency, motionMode: chartAppearance.motion.mode,
                                onOpen: { openNativeSlice($0, frames: frames) },
                                onReturn: returnToFrame, onStyle: { chartAppearance.choose($0) })
                                .opacity(chartReady ? 1 : 0).accessibilityHidden(!chartReady)
                        }
                        if !chartReady {
                            VStack(spacing: 8) {
                                DelayedActivityIndicator(active: drill.loading)
                                Text(emptyChartMessage).interfaceFont(.caption).multilineTextAlignment(.center)
                                    .foregroundStyle(.secondary)
                            }.padding(12).accessibilityIdentifier("storage-chart-placeholder")
                        }
                    }.frame(width: showsMap ? 325 : compact ? 200 : overview ? 250 : 300, height: chartHeight)
                    VStack(alignment: .leading, spacing: 5) {
                      breakdownContext(chartReady: chartReady)
                      if chartReady, let frame = frames.last {
                        ForEach(Array(frame.slices.prefix(compact ? 5 : 15).enumerated()), id: \.element.id) { index, slice in
                            if slice.canOpen {
                                Button { openNativeSlice(index, frames: frames) } label: { nativeLegend(slice) }
                                    .buttonStyle(.plain).disabled(drill.loading).help(explanation(for: slice) + " Open stored breakdown.")
                            } else { nativeLegend(slice).help(explanation(for: slice)) }
                        }
                        if compact && frame.slices.count > 5 { Text("\(frame.slices.count - 5) more groups in Full Analysis").interfaceFont(.caption).foregroundStyle(.secondary) }
                        if displayGroup == .layouts, drill.levels.isEmpty, baseRows.count > 5 {
                            Menu("All \(baseRows.count) layouts") {
                                ForEach(Array(baseRows.enumerated()), id: \.offset) { _, row in
                                    Button("\(row.title) · \(storageMetricText(row.bytes[metric], files: row.files))") { open(row) }
                                }
                            }.fixedSize(horizontal: true, vertical: false).disabled(drill.loading)
                        }
                      }
                      if let selection = drill.selectedPurposeLocation {
                          purposeLocationDetails(selection)
                      }
                    }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: chartHeight, alignment: .top)
            if !drill.locationMessage.isEmpty { Text(drill.locationMessage).interfaceFont(.caption).foregroundStyle(.secondary) }
            if drill.hasConfirmedPurposeChanges, drill.current?.purposeTarget != nil {
                Text("Confirmed moved locations are hidden · sizes remain recorded until the next scan.").interfaceFont(.caption).foregroundStyle(.secondary)
            }
            Text(report.isProvisional ? "The chart shows counted files, not scan progress." : report.isComplete ? "Sizes from this scan" : "Counted files only · some items weren’t included")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            if displayGroup == .projects {
                Text("\(report.projectCount) observed project scopes · nested projects excluded from their parent.").interfaceFont(.caption).foregroundStyle(.secondary)
            } else if displayGroup == .fileTypes {
                Text("Grouped by filename.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("File contents were not read. Unfamiliar or missing extensions remain Other.")
            } else if displayGroup == .roles {
                Text("Purpose is inferred from folder layouts.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("These hints do not verify app ownership or cleanup safety. Select a section to inspect its stored subtotals.")
            } else if displayGroup == .layouts {
                Text("Recognized app and library folders.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("An alternate view of the same counted files. Unclassified layouts lack a supported rule or enough context. No file contents or manifests were read.")
            } else {
                Text("Select a chart segment or folder row to explore stored subtotals. Other folders remain available in the full folder table.").interfaceFont(.caption).foregroundStyle(.secondary)
            }
            if report.crossFolderHardlinkObjects > 0 {
                let count = report.crossFolderHardlinkObjects
                let summary = count == 1 ? "One file has names in multiple folders." : "\(count.formatted()) files have names in multiple folders."
                Text(summary + " Group totals may overlap physical storage.").interfaceFont(.caption).foregroundStyle(.secondary)
            } else if !report.crossFolderHardlinkCountIsKnown {
                Text("Shared storage may be counted more than once.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("Hard links and shared APFS data can overlap physical storage. These totals do not measure exclusive or reclaimable space.")
            }
        }
        .onChange(of: allocated) { _, _ in drill.setMetric(metric) }
        .onChange(of: drill.current?.id) { _, _ in showsOtherExplanation = false }
        .onDisappear { showsOtherExplanation = false }
        .onChange(of: drill.scopeIdentity) { _, _ in
            if group == .folders && drill.canBrowse { drill.openRootFolder(title: folderRootTitle) }
            if group == .layouts && drill.canShowApplicationLayouts { drill.loadApplicationLayouts() }
        }
        .onChange(of: drill.canBrowse) { _, available in if !available && group == .folders { chosenGroup = .fileTypes } }
        .onChange(of: drill.canShowApplicationLayouts) { _, available in if !available && group == .layouts { chosenGroup = .fileTypes } }
        #if DEBUG
        return content.onReceive(StorageChartIntegration.groupSelectionForQualification) { selection in
            let (scope, name) = selection
            if (compact || overview) && drill.scopeIdentity == scope, let value = Group(rawValue: name) { selectGroup(value) }
        }
        #else
        return content
        #endif
    }
    @ViewBuilder private func purposeLocationDetails(_ selection: StorageBreakdownChartModel.PurposeLocationSelection) -> some View {
        let location = selection.location
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    purposeLocationHeading(location)
                    Spacer(minLength: 6)
                    purposeLocationActions(selection)
                }
                VStack(alignment: .leading, spacing: 8) {
                    purposeLocationHeading(location)
                    purposeLocationActions(selection)
                }
            }
            Text(location.recordedPath(scopeName: folderRootTitle)).interfaceFont(.caption).foregroundStyle(.secondary)
                .lineLimit(3).textSelection(.enabled)
                .help("Recorded location label. An ellipsis means earlier components are hidden. Actions resolve the exact recorded identity and check the current location; this label is never used as a path.")
            if !location.matchesWholeRecordedLocation {
                Text("The matching portion is \(storageMetricText(location.matchingValue.bytes[metric], files: location.matchingValue.counts.regularFiles)); the whole recorded folder is \(storageMetricText(location.wholeRecordedValue.bytes[metric], files: location.wholeRecordedValue.counts.regularFiles)). Open it to choose specific items.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .toolPageEntrance(location.id, enabled: chartAppearance.motion.allows(.pages), mode: chartAppearance.motion.mode, initiallyRevealed: false)
    }
    func purposeLocationHeading(_ location: StoredPurposeLocation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "folder")
                Text(location.title(scopeName: folderRootTitle)).fontWeight(.medium)
                if !location.matchesWholeRecordedLocation { Text("Mixed").foregroundStyle(.secondary) }
            }.interfaceFont(.callout)
            if location.matchesWholeRecordedLocation {
                Text("\(storageMetricText(location.wholeRecordedValue.bytes[metric], files: location.wholeRecordedValue.counts.regularFiles)) · \(location.wholeRecordedValue.counts.regularFiles.formatted()) recorded \(location.wholeRecordedValue.counts.regularFiles == 1 ? "file" : "files")")
                    .interfaceFont(.caption).monospacedDigit()
                    .help(location.isSourceRoot ? "Scan and drive roots stay protected." : "Review acts on the entire folder. Apps may still need these files; current contents and access are checked again.")
            }
        }
    }
    @ViewBuilder private func purposeLocationActions(_ selection: StorageBreakdownChartModel.PurposeLocationSelection) -> some View {
        if drill.onLocationAction != nil || onRankPurposeFolder != nil && !selection.location.isSourceRoot {
            ViewThatFits(in: .horizontal) {
                purposeLocationButtons(selection, vertical: false)
                purposeLocationButtons(selection, vertical: true)
            }
        } else if let onOpenFullAnalysis {
            Button("Open Full Analysis") { onOpenFullAnalysis() }
        }
    }
    @ViewBuilder private func purposeLocationButtons(_ selection: StorageBreakdownChartModel.PurposeLocationSelection, vertical: Bool) -> some View {
        let location = selection.location
        let content = SwiftUI.Group {
            if let onRankPurposeFolder, !location.isSourceRoot {
                Button("Largest Files in This Folder") { onRankPurposeFolder(selection, allocated ? .allocated : .logical) }
                    .disabled(drill.loading || drill.locationActionRunning)
                    .help("Rank all files recorded in this folder, including files with another purpose.")
            }
            if drill.onLocationAction != nil {
                Button("Show in Explorer") { drill.actOnPurposeLocation(selection, action: .showInExplorer) }
                    .disabled(!drill.canActOnPurposeLocation(selection, action: .showInExplorer))
                Menu("More") {
                    Button("Properties") { drill.actOnPurposeLocation(selection, action: .properties) }
                        .disabled(!drill.canActOnPurposeLocation(selection, action: .properties))
                    Button("Copy Path") { drill.actOnPurposeLocation(selection, action: .copyPath) }
                        .disabled(!drill.canActOnPurposeLocation(selection, action: .copyPath))
                }
            }
            if drill.onLocationAction != nil, StoredLocationAction.reviewTrash.availableInCurrentBuild,
               location.matchesWholeRecordedLocation, !location.isSourceRoot {
                Button("Review whole folder…") { drill.actOnPurposeLocation(selection, action: .reviewTrash) }
                    .disabled(!drill.canActOnPurposeLocation(selection, action: .reviewTrash))
                    .help("Review moving the entire folder to Trash, including files outside this filter.")
                    .background {
                        #if DEBUG
                        if StoragePurposeLocationProbe.enabled { StoragePurposeReviewBounds(node: location.id) }
                        #endif
                    }
            }
        }
        if vertical { VStack(alignment: .leading, spacing: 7) { content } }
        else { HStack(spacing: 8) { content } }
    }
    #if DEBUG
    static func verificationView(report: AnalysisAttributionReport, drill: StorageBreakdownChartModel) -> Self {
        var view = Self(report: report, drill: drill, folderRootTitle: "Generated layout sample")
        view._chosenGroup = State(initialValue: .roles)
        return view
    }
    static func applicationLayoutsVerificationView(report: AnalysisAttributionReport, drill: StorageBreakdownChartModel) -> Self {
        var view = Self(report: report, drill: drill, folderRootTitle: "Generated layout sample")
        view._chosenGroup = State(initialValue: .layouts)
        return view
    }
    #endif
    func nativeLegend(_ slice: StorageChartSlice) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Circle().fill(Color(red: slice.tint.red, green: slice.tint.green, blue: slice.tint.blue)).frame(width: 7, height: 7)
            Text(slice.title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(slice.amount).monospacedDigit()
            if slice.canOpen { Image(systemName: slice.id.hasPrefix("purpose-location-") ? "info.circle" : "chevron.right").interfaceFont(.caption2).foregroundStyle(.secondary) }
        }.interfaceFont(.caption).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

struct AppStorageAccountingView: View {
    let rows: [AppStorageComponent]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("App-owned components").interfaceFont(.headline)
            Text("Declared app-state components and the separately measured temporary-analysis pool. These interval observations do not add to the directory chart or describe reclaimable space.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(row.title).interfaceFont(.callout.weight(.medium))
                        Spacer()
                        Text(row.logical).monospacedDigit().interfaceFont(.callout)
                    }
                    Text("Observed allocation: \(row.allocation)").interfaceFont(.caption)
                    Text(row.note).interfaceFont(.caption).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}
