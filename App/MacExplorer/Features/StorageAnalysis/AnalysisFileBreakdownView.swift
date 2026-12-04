import SwiftUI
@_spi(ApplicationOwnership) import StorageAnalysis

struct AnalysisFileBreakdownView: View {
    private struct Entry {
        let title: String
        let totals: StoredExtensionBreakdown.Totals
        var open: (() -> Void)? = nil

        var measuredBytes: UInt64? { totals.names > totals.unknown ? totals.knownBytes : nil }
    }

    let panel: PagedAnalysisBrowserModel.FileBreakdownPanel
    let folder: String
    let metric: AnalysisLargestFileMetric
    let canSelectWithoutSupportedSuffix: Bool
    let select: (AnalysisFileExtension) -> Void
    let selectType: (AnalysisFileType) -> Void
    let selectBand: (AnalysisFileSizeBand) -> Void
    let canCopy: Bool
    let copy: () -> Void
    let retry: () -> Void
    let dismiss: () -> Void
    var dismissTitle = "Close"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(panel.kind.rawValue).interfaceFont(.headline)
            Text(folder + " · " + metric.title)
                .interfaceFont(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(folder)
            switch panel {
            case .loading:
                ProgressView("Reading recorded file sizes…").controlSize(.small).padding(.vertical, 10)
            case .busy:
                Text("The recorded analysis is busy.").foregroundStyle(.secondary)
            case .unavailable:
                Text("This breakdown could not be read. Run a new analysis to refresh it.")
            case .report(.distinctLimit):
                Text("More than 4,096 extensions were recorded here. Choose a smaller folder for an exact breakdown.")
            case .report(.exact(let report)):
                breakdown("Extension", total: report.total, rows: extensionEntries(report))
            case .types(let report):
                breakdown("File Type", total: report.total, rows: report.rows.map { item in
                    .init(title: item.type.title, totals: item.totals,
                        open: item.totals.names > item.totals.unknown ? { selectType(item.type) } : nil)
                })
            case .sizes(let report):
                if report.usesFilters {
                    Text("Matching the active filters").interfaceFont(.caption).foregroundStyle(.secondary)
                }
                breakdown("Size Band", total: report.total, rows: sizeEntries(report), filtersApplied: report.usesFilters)
            }
            HStack {
                if canCopy { Button("Copy Breakdown", action: copy) }
                if case .busy = panel { Button("Try Again", action: retry) }
                Spacer()
                Button(dismissTitle, action: dismiss).keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: InterfaceMetrics.points(440))
    }

    private func extensionEntries(_ report: StoredExtensionBreakdown.Report) -> [Entry] {
        var entries = report.rows.map { item in
            Entry(title: "." + item.fileExtension.value, totals: item.totals, open: { select(item.fileExtension) })
        }
        if report.remainingExtensions.names > 0 { entries.append(.init(title: "Other extensions", totals: report.remainingExtensions)) }
        let without = report.withoutExtension
        if without.names > 0 {
            let filter = AnalysisFileExtension.withoutSupportedSuffix
            entries.append(.init(title: filter.displayName, totals: without,
                open: canSelectWithoutSupportedSuffix && without.names > without.unknown ? { select(filter) } : nil))
        }
        return entries
    }

    private func sizeEntries(_ report: StoredSizeBreakdown) -> [Entry] {
        var entries = report.rows.map { item in
            Entry(title: item.band.title, totals: item.totals, open: { selectBand(item.band) })
        }
        if report.unmeasured.names > 0 { entries.append(.init(title: "Size unavailable", totals: report.unmeasured)) }
        return entries
    }

    @ViewBuilder private func breakdown(_ heading: String, total: StoredExtensionBreakdown.Totals, rows: [Entry],
                                        filtersApplied: Bool = false) -> some View {
        if total.names == 0 {
            Text(filtersApplied ? "No recorded files match these filters." : "No file names were observed here.")
                .foregroundStyle(.secondary)
        } else {
            let showsComposition = rows.count { ($0.measuredBytes ?? 0) > 0 } > 1
            let colors = showsComposition ? rows.indices.map {
                Color(nsColor: StorageChartPalette.candidates[$0 % StorageChartPalette.candidates.count].nsColor)
            } : []
            HStack {
                Text(heading)
                Spacer()
                Text("Names").frame(width: InterfaceMetrics.points(62), alignment: .trailing)
                Text("Recorded Size").frame(width: InterfaceMetrics.points(98), alignment: .trailing)
                Text("Share").frame(width: AnalysisMeasuredShare.columnWidth, alignment: .trailing)
            }
            .padding(.trailing, InterfaceMetrics.points(19))
            .interfaceFont(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rows.indices, id: \.self) { index in
                        let item = rows[index]
                        let color = showsComposition && (item.measuredBytes ?? 0) > 0 ? colors[index] : Color.clear
                        if let open = item.open {
                            Button(action: open) { row(item, measured: total.knownBytes, color: color).contentShape(Rectangle()) }
                                .buttonStyle(.plain).foregroundStyle(.primary)
                                .help("Show the largest files in \(item.title)")
                        } else { row(item, measured: total.knownBytes, color: color) }
                    }
                }
            }
            .frame(height: InterfaceMetrics.points(CGFloat(min(showsComposition ? 216 : 264, rows.count * 27 + 4))))
            Divider()
            if showsComposition {
                composition(total: total, rows: rows, colors: colors)
            } else {
                row(.init(title: "Total", totals: total), measured: total.knownBytes, color: .clear)
            }
            let missing = total.unknown
            if missing != 0 {
                Text("\(missing.formatted()) with unknown size are excluded from byte totals.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            Text(metric == .allocated ? "Counts are per name. Hard links and shared blocks may overlap."
                : "Counts are per name. Hard links can appear more than once.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func composition(total: StoredExtensionBreakdown.Totals, rows: [Entry], colors: [Color]) -> some View {
        let slices = zip(rows, colors).map { entry, color in
            StorageRingItem(title: entry.title, amount: entry.measuredBytes.map(FileSizeText.unsigned) ?? "Size unavailable",
                bytes: entry.measuredBytes, canOpen: entry.open != nil, color: color)
        }
        return HStack(spacing: 10) {
            StorageRingChart(items: slices) { rows[$0].open?() }
                .frame(width: InterfaceMetrics.points(102), height: InterfaceMetrics.points(102))
                .accessibilityIdentifier("analysis-file-composition")
            VStack(alignment: .leading, spacing: 4) {
                Text(FileSizeText.unsigned(total.knownBytes)).interfaceFont(.title2.weight(.semibold)).monospacedDigit()
                Text("\(total.names.formatted()) recorded names").interfaceFont(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ item: Entry, measured: UInt64, color: Color) -> some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: InterfaceMetrics.points(7), height: InterfaceMetrics.points(7)).accessibilityHidden(true)
            Text(item.title).lineLimit(1)
            Spacer()
            Text(item.totals.names.formatted()).frame(width: InterfaceMetrics.points(62), alignment: .trailing)
            Text(item.measuredBytes.map(FileSizeText.unsigned) ?? "—")
                .frame(width: InterfaceMetrics.points(98), alignment: .trailing)
            AnalysisMeasuredShare(bytes: item.measuredBytes, total: measured)
            Image(systemName: "chevron.right").foregroundStyle(.secondary).opacity(item.open == nil ? 0 : 1)
                .accessibilityHidden(true).frame(width: InterfaceMetrics.points(12))
        }
        .monospacedDigit()
        .interfaceFont(.callout)
        .padding(.vertical, 3)
    }
}

struct AnalysisMeasuredShare: View {
    let bytes: UInt64?
    let total: UInt64?

    static var columnWidth: CGFloat { InterfaceMetrics.points(90) }

    static func fraction(_ bytes: UInt64?, of total: UInt64?) -> Double? {
        guard let bytes, let total, total > 0, bytes <= total else { return nil }
        return Double(bytes) / Double(total)
    }

    static func percentage(_ fraction: Double) -> String {
        let format = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0...1))
        return fraction > 0 && fraction < 0.001 ? "<\(0.001.formatted(format))" : fraction.formatted(format)
    }

    var spokenSummary: String {
        guard let fraction = Self.fraction(bytes, of: total) else { return "Share of recorded size unavailable" }
        return "\(Self.percentage(fraction)) of recorded size"
    }

    var body: some View {
        HStack(spacing: 5) {
            if let fraction = Self.fraction(bytes, of: total) {
                let width = InterfaceMetrics.points(28)
                Capsule().fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.accentColor).frame(width: width * CGFloat(fraction))
                    }
                    .frame(width: width, height: InterfaceMetrics.points(5))
                    .accessibilityHidden(true)
                Text(Self.percentage(fraction)).accessibilityLabel(spokenSummary)
            } else {
                Text("—").accessibilityLabel(spokenSummary)
            }
        }
        .foregroundStyle(.secondary)
        .frame(width: Self.columnWidth, alignment: .trailing)
    }
}
