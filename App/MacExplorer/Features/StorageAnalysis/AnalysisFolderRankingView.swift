import SwiftUI
@_spi(ApplicationOwnership) import StorageAnalysis

struct AnalysisFolderRankingView: View {
    @ObservedObject var model: PagedAnalysisBrowserModel
    @State private var showsSizeMap = true
    @State private var editingExtension = false
    @State private var extensionDraft = ""
    @State private var extensionPresentation: UUID?
    private var metric: AnalysisLargestFileMetric { model.displayedFolderRankingMetric }

    var body: some View {
        Group {
            if let selection = model.rankedFolderBreakdownSelection, let panel = model.fileBreakdownPanel {
                let presentation = model.fileBreakdownPresentation
                ScrollView {
                    AnalysisFileBreakdownView(panel: panel, folder: selection.title + (selection.directFilesOnly ? " · Direct files" : " and subfolders"),
                        metric: metric, canSelectWithoutSupportedSuffix: model.canFilterWithoutSupportedExtension,
                        select: { model.limitLargestFiles(to: $0, in: selection) },
                        selectType: { model.limitLargestFiles(to: $0, in: selection) },
                        selectBand: { model.limitLargestFiles(to: $0, in: selection) },
                        canCopy: model.canCopyFileBreakdown, copy: { model.copyFileBreakdown(presentation: presentation) },
                        retry: { model.retryFileBreakdown(presentation: presentation) },
                        dismiss: model.dismissFileBreakdown, dismissTitle: "Back to Folders")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { ranking }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier("analysis-largest-folders-report")
    }

    private var ranking: some View {
        VStack(alignment: .leading, spacing: 8) {
            AdaptiveToolColumns(minimumWidth: 435) {
                if model.canRankDirectFiles {
                    Picker("Folder scope", selection: Binding(get: { model.folderRankingScope }, set: model.changeFolderRankingScope)) {
                        ForEach(PagedAnalysisBrowserModel.FolderRankingScope.allCases, id: \.self) { scope in
                            Text(scope.rawValue).tag(scope)
                        }
                    }.pickerStyle(.segmented).labelsHidden()
                        .frame(width: InterfaceMetrics.points(185))
                        .accessibilityIdentifier("analysis-folder-rank-scope")
                }
            } trailing: {
                Picker("Rank folders by", selection: Binding(get: { model.folderRankingMetric }, set: model.changeFolderRankingMetric)) {
                    Text("Logical Size").tag(AnalysisLargestFileMetric.logical)
                    Text("Allocated Size").tag(AnalysisLargestFileMetric.allocated)
                }.pickerStyle(.segmented).labelsHidden()
                    .frame(width: InterfaceMetrics.points(230))
                    .accessibilityIdentifier("analysis-folder-rank-metric")
                    .frame(maxWidth: .infinity, alignment: model.canRankDirectFiles ? .trailing : .leading)
            }.controlSize(.small)
            let tiles = model.folderRankingTiles
            HStack {
                if let scope = model.folderRankingScopeLabel {
                    if let previous = model.previousRankedFolder {
                        let presentation = model.folderRankingPresentation
                        let previousLabel = previous.recordedPath ?? previous.title
                        Button {
                            model.rankFoldersBack(presentation: presentation)
                        } label: {
                            Label("Back to \(previousLabel)", systemImage: "chevron.left")
                        }.labelStyle(.iconOnly).controlSize(.small)
                            .help("Back to \(previousLabel)")
                            .accessibilityIdentifier("analysis-folder-rank-back")
                    }
                    Text(model.showsPreviousFolderRanking ? "Updating ranking…" : "Within \(scope)")
                        .lineLimit(1).truncationMode(.middle).help(scope)
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    Button("All Folders") { model.rankFoldersEverywhere() }.controlSize(.small)
                } else {
                    Text(model.showsPreviousFolderRanking ? previousRankingCaption
                         : model.folderRankingScope == .topLevel ? "Top-level folders include their subfolders."
                         : "Ranks every folder by the files directly inside it.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if model.canFilterFolderRankingByExtension {
                    folderFilter
                } else if !model.folderRankingTypes.isEmpty {
                    Picker("File Type", selection: Binding(get: { model.folderRankingType }, set: model.changeFolderRankingType)) {
                        Text("All File Types").tag(AnalysisFileType?.none)
                        ForEach(model.folderRankingTypes, id: \.self) { type in
                            Text(type.title).tag(Optional(type))
                        }
                    }.labelsHidden().controlSize(.small).frame(maxWidth: InterfaceMetrics.points(185))
                        .help("Rank folders by the selected file type")
                        .accessibilityIdentifier("analysis-folder-rank-type")
                }
                if !tiles.isEmpty {
                    Toggle("Size Map", isOn: $showsSizeMap).toggleStyle(.button).controlSize(.small)
                        .accessibilityIdentifier("analysis-folder-size-map-toggle")
                }
                let presentation = model.folderRankingPresentation
                Button {
                    model.copyFolderRanking(presentation: presentation)
                } label: {
                    Label("Copy Folder Ranking", systemImage: "document.on.document")
                }.labelStyle(.iconOnly).controlSize(.small)
                    .help("Copy the displayed folder ranking")
                    .disabled(!model.canCopyFolderRanking)
                    .accessibilityIdentifier("analysis-folder-rank-copy")
            }
            if showsSizeMap, !tiles.isEmpty {
                let presentation = model.folderRankingPresentation
                StorageTileMap(slices: tiles.map(\.slice), actionHint: folderActionHint,
                    accessibilityName: model.showsPreviousFolderRanking ? "Previous size map. Ranking folders."
                        : "Area by measured size. Use the map or list to open ranked files.",
                    accessibilityID: "analysis-folder-size-map") { index in
                        guard tiles.indices.contains(index), let target = tiles[index].target else { return }
                        switch target {
                        case .folder(let id): model.rankFiles(fromFolderRanking: id, presentation: presentation)
                        case .directFiles: model.rankDirectFilesFromFolderRanking(presentation: presentation)
                        }
                    }
                    .frame(height: InterfaceMetrics.points(110))
                    .allowsHitTesting(!model.showsPreviousFolderRanking)
                    .opacity(model.showsPreviousFolderRanking ? 0.65 : 1)
            }
            rankingReport.disabled(model.showsPreviousFolderRanking)
            if !model.actionMessage.isEmpty {
                Text(model.actionMessage).interfaceFont(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("analysis-ranked-location-status")
            }
        }
    }

    private var folderFilter: some View {
        let title = model.folderRankingFileExtension?.displayName ?? model.folderRankingType?.title ?? "All File Types"
        let presentation = model.folderRankingPresentation
        return Menu {
            Button("All File Types") { model.changeFolderRankingType(nil) }
            Menu("File Type") {
                ForEach(model.folderRankingTypes, id: \.self) { type in
                    Button(type.title) { model.changeFolderRankingType(type) }
                }
            }
            Divider()
            if model.canFilterFolderRankingWithoutSupportedExtension {
                Button(AnalysisFileExtension.withoutSupportedSuffix.displayName) {
                    model.changeFolderRankingExtension(.withoutSupportedSuffix, presentation: presentation)
                }
            }
            Button("Filter by Extension…") {
                let suffix = model.folderRankingFileExtension
                extensionDraft = suffix?.isWithoutSupportedSuffix == false ? suffix?.value ?? "" : ""
                extensionPresentation = model.folderRankingPresentation
                editingExtension = true
            }
        } label: { Text(title).lineLimit(1) }
        .controlSize(.small)
        .frame(maxWidth: InterfaceMetrics.points(185))
        .accessibilityLabel("Filter ranked folders")
        .accessibilityValue(title)
        .accessibilityIdentifier("analysis-folder-rank-type")
        .popover(isPresented: $editingExtension, arrowEdge: .bottom) {
            let suffix = AnalysisFileExtension(extensionDraft)
            VStack(alignment: .leading, spacing: 10) {
                Text("Filter by Extension").interfaceFont(.headline)
                TextField("Filename extension", text: $extensionDraft, prompt: Text("e.g. mov"))
                    .accessibilityLabel("Filename extension")
                HStack {
                    Spacer()
                    Button("Cancel") { editingExtension = false }.keyboardShortcut(.cancelAction)
                    Button("Filter") {
                        if let suffix, let extensionPresentation {
                            model.changeFolderRankingExtension(suffix, presentation: extensionPresentation)
                        }
                        editingExtension = false
                    }.keyboardShortcut(.defaultAction)
                        .disabled(suffix == nil || extensionPresentation != model.folderRankingPresentation)
                }
            }.padding(14).frame(width: InterfaceMetrics.points(260))
        }
    }

    @ViewBuilder private var rankingReport: some View {
        switch model.displayedFolderRankingPanel {
        case .topLevel(let report):
            topLevelResults(report)
        case .directFiles(let report):
            directResults(report)
        case .busy:
            let presentation = model.folderRankingPresentation
            Text("The recorded analysis is busy.").foregroundStyle(.secondary)
            Button("Try Again") { model.retryFolderRanking(presentation: presentation) }
            Spacer(minLength: 0)
        case .unavailable:
            Text("The recorded folders couldn’t be ranked.").foregroundStyle(.secondary)
            Spacer(minLength: 0)
        case .loading, nil:
            ProgressView("Ranking folders from this analysis…").controlSize(.small)
            Spacer(minLength: 0)
        }
    }

    private func topLevelResults(_ report: StoredAnalysisBreakdown) -> some View {
        let all = report.value.bytes[metric.byteMetric]
        let measured = all.overflowed ? nil : all.knownBytes
        return VStack(alignment: .leading, spacing: 6) {
            if report.value.counts.regularFiles == 0 {
                let matching = emptyFilterCaption(suffix: report.fileExtension, type: model.displayedFolderRankingType)
                Text(matching ?? "No files were observed in this analysis.").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(report.rows.filter { $0.value.counts.regularFiles > 0 }) { row in
                            if let folder = row.folder {
                                folderRow(folder, title: row.title, location: nil, value: row.value, measured: measured)
                            } else if model.canOpenDirectFilesFromFolderRanking {
                                directFilesRow(row, measured: measured)
                            } else {
                                aggregateRow(row.title, symbol: "doc.on.doc", value: row.value, measured: measured)
                            }
                            Divider()
                        }
                        if report.remainder.counts.regularFiles > 0 {
                            aggregateRow("Other top-level folders", symbol: "ellipsis", value: report.remainder, measured: measured)
                        }
                    }
                }
                Text("Share of measured size").interfaceFont(.caption).foregroundStyle(.secondary)
            }
            measurementNotes(all)
        }
    }

    private func directResults(_ report: StoredLargestDirectFolders) -> some View {
        let all = report.total.bytes[metric.byteMetric]
        let measured = all.overflowed ? nil : all.knownBytes
        return VStack(alignment: .leading, spacing: 6) {
            if report.folders.isEmpty {
                let matching = emptyFilterCaption(suffix: report.fileExtension, type: report.fileType)
                let message = (report.total.counts.regularFiles == 0 ? matching : nil) ?? "No folder has a measured size above zero."
                Text(message).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(report.folders) { folder in
                            let path = folder.recordedLocationLabel
                            let title = folder.title ?? path
                            folderRow(folder.id, title: title, location: title == path ? nil : path,
                                      value: folder.value, measured: measured)
                            Divider()
                        }
                        if report.remainder.counts.regularFiles > 0 {
                            aggregateRow("Other folders", symbol: "ellipsis", value: report.remainder, measured: measured)
                        }
                    }
                }
                HStack(spacing: 8) {
                    Text("\(report.folders.count) of \(report.rankableFolders.formatted()) ranked folders · Share of measured size")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    if model.offersExpandedDirectFolders {
                        let limit = model.showsExpandedDirectFolders ? StoredLargestDirectFolders.standardLimit : StoredLargestDirectFolders.expandedLimit
                        Button("Show \(limit)", action: model.toggleExpandedDirectFolders)
                            .controlSize(.small)
                            .accessibilityIdentifier("analysis-direct-folders-limit")
                    }
                }
            }
            measurementNotes(all)
        }
    }

    private func emptyFilterCaption(suffix: AnalysisFileExtension?, type: AnalysisFileType?) -> String? {
        if let suffix {
            return suffix.isWithoutSupportedSuffix ? "No files without a supported extension were recorded here."
                : "No recorded files have the \(suffix.displayName) extension."
        }
        return type == nil ? nil : "No recorded files match this type."
    }

    private var previousRankingCaption: String {
        let type = model.displayedFolderRankingExtension.map {
            $0.isWithoutSupportedSuffix ? "files without a supported extension" : "the \($0.displayName) extension"
        }
            ?? model.displayedFolderRankingType?.title ?? "all file types"
        return "Updating ranking… Showing previous sizes for \(type)."
    }

    @ViewBuilder private func measurementNotes(_ all: AnalysisMetricSubtotal) -> some View {
        let unknown = all.notReturnedCount + all.failedCount
        if all.overflowed {
            Text("The recorded total exceeds the size limit.").interfaceFont(.caption).foregroundStyle(.secondary)
        }
        if unknown > 0 {
            Text("\(unknown.formatted()) file names had no recorded size.").interfaceFont(.caption).foregroundStyle(.secondary)
        }
        if metric == .allocated {
            Text("Hard links and shared blocks can overlap across folders.").interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func aggregateRow(_ title: String, symbol: String, value: StoredAnalysisValue, measured: UInt64?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 4)
            recordedAmount(value, measured: measured)
        }.padding(.vertical, 8).foregroundStyle(.secondary)
    }

    private func directFilesRow(_ row: StoredAnalysisBreakdownRow, measured: UInt64?) -> some View {
        let presentation = model.folderRankingPresentation
        return Button {
            model.rankDirectFilesFromFolderRanking(presentation: presentation)
        } label: {
            rankedEntryLabel(row.title, symbol: "doc.on.doc", location: nil, value: row.value, measured: measured)
        }.buttonStyle(.plain)
            .help("Rank files directly in this folder")
            .accessibilityLabel(row.title)
            .accessibilityValue(recordedAmount(row.value, measured: measured).spokenSummary)
            .accessibilityIdentifier("analysis-open-direct-files")
    }

    private func rankedEntryLabel(_ title: String, symbol: String, location: String?, value: StoredAnalysisValue,
                                  measured: UInt64?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                if let location {
                    Text(location).lineLimit(1).truncationMode(.middle)
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            recordedAmount(value, measured: measured)
            Image(systemName: "chevron.right").interfaceFont(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
        }.padding(.vertical, 8).contentShape(Rectangle())
    }

    private func folderRow(_ id: UInt64, title: String, location: String?, value: StoredAnalysisValue, measured: UInt64?) -> some View {
        let presentation = model.folderRankingPresentation
        return Button {
            model.rankFiles(fromFolderRanking: id, presentation: presentation)
        } label: {
            rankedEntryLabel(title, symbol: "folder", location: location, value: value, measured: measured)
        }.buttonStyle(.plain)
            .help(folderActionHint)
            .contextMenu {
                if model.canRankFoldersInside(id, presentation: presentation) {
                    Button("Rank Folders Inside") { model.rankFoldersInside(id, presentation: presentation) }
                }
                if model.offersFileTypeBreakdown {
                    Button("File Type Breakdown…") { model.showRankedFileBreakdown(.fileTypes, folder: id, presentation: presentation) }
                        .disabled(!model.canShowRankedFileBreakdown(.fileTypes, folder: id, presentation: presentation))
                    Button("Size Breakdown…") { model.showRankedFileBreakdown(.sizes, folder: id, presentation: presentation) }
                        .disabled(!model.canShowRankedFileBreakdown(.sizes, folder: id, presentation: presentation))
                }
                if model.offersExtensionBreakdown {
                    Button("Extension Breakdown…") { model.showRankedFileBreakdown(.extensions, folder: id, presentation: presentation) }
                        .disabled(!model.canShowRankedFileBreakdown(.extensions, folder: id, presentation: presentation))
                }
                if model.offersRankedFolderLocations {
                    if model.offersFileTypeBreakdown || model.offersExtensionBreakdown { Divider() }
                    ForEach([StoredLocationAction.showInExplorer, .properties, .copyPath], id: \.self) { action in
                        Button(action.rawValue) { model.act(action, onRankedFolder: id, presentation: presentation) }
                            .disabled(!model.canActOnRankedFolder(id, presentation: presentation))
                    }
                }
            }
    }

    private var folderActionHint: String {
        model.folderRankingScope == .directFiles ? "Rank files directly in this folder" : "Rank files in this folder and subfolders"
    }

    private func recordedAmount(_ value: StoredAnalysisValue, measured: UInt64?) -> RecordedAmount {
        .init(files: value.counts.regularFiles, amount: value.bytes[metric.byteMetric], measured: measured)
    }

    private struct RecordedAmount: View {
        let files: UInt64
        let amount: AnalysisMetricSubtotal
        let measured: UInt64?

        private var fileCount: String { files == 1 ? "1 file" : "\(files.formatted()) files" }
        private var subtotal: String? {
            let unknown = amount.notReturnedCount + amount.failedCount
            return amount.knownBytes.map { (unknown > 0 ? "≥ " : "") + FileSizeText.unsigned($0) }
        }
        private var share: AnalysisMeasuredShare { .init(bytes: amount.knownBytes, total: measured) }
        var spokenSummary: String { "\(fileCount), \(subtotal ?? "Size unavailable"), \(share.spokenSummary)" }

        var body: some View {
            HStack(spacing: 12) {
                Text(fileCount).foregroundStyle(.secondary)
                Text(subtotal ?? "—").frame(minWidth: InterfaceMetrics.points(95), alignment: .trailing)
                share
            }.interfaceFont(.caption).monospacedDigit().lineLimit(1)
        }
    }
}
