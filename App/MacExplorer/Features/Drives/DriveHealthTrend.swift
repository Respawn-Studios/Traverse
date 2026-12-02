import Charts
import SwiftUI

struct DriveHealthTrend: View {
    @ObservedObject var model: ApplicationDriveDetails
    var recordedPoints: [DriveHealthTrendPoint]? = nil
    @State private var showsHistory = false
    @State private var hoveredReading: UUID?
    @State private var selectedReading: UUID?
    @Environment(\.interfaceScale) private var interfaceScale
    private var points: [DriveHealthTrendPoint] { recordedPoints ?? model.healthHistory }
    private var selectedIndex: Int? {
        points.firstIndex { $0.id == selectedReading } ?? points.indices.last
    }
    private var displayedReading: DriveHealthTrendPoint? {
        points.first { $0.id == hoveredReading } ?? selectedIndex.map { points[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(recordedPoints == nil ? "Temperature" : "Temperature during test", systemImage: "waveform.path.ecg").interfaceFont(.headline)
            if let reading = displayedReading, let index = selectedIndex {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(reading.capturedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute().second()))
                            .interfaceFont(.caption.weight(.medium)).monospacedDigit()
                        Spacer(minLength: 6)
                        Button { select(index - 1) } label: { Image(systemName: "chevron.left") }
                            .accessibilityLabel("Older SMART reading").help("Older reading").disabled(index == 0)
                        Button { select(index + 1) } label: { Image(systemName: "chevron.right") }
                            .accessibilityLabel("Newer SMART reading").help("Newer reading").disabled(index == points.count - 1)
                        Button("Latest") { hoveredReading = nil; selectedReading = nil }
                            .accessibilityLabel("Follow latest SMART reading")
                            .disabled(selectedReading == nil && hoveredReading == nil)
                    }.controlSize(.small)
                    measurements(reading)
                }
            }
            if points.contains(where: { $0.temperature != nil }) {
                temperatureChart
            } else {
                Text(recordedPoints == nil ? "A temperature trend appears when this drive supplies readings." : "No temperature readings were captured during this test.")
                    .interfaceFont(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120)
            }
            Text(recordedPoints == nil ? "Recent readings stay in this window. Some drive counters update less often than the selected interval." : "Recorded with this benchmark. Live SMART readings remain in the summary above.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            if points.contains(where: { $0.samplingGapBefore || $0.temperature == nil }) {
                Text("Line breaks mark intervals without temperature samples. Missing values are not estimated.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("Reading history · \(points.count)", isExpanded: $showsHistory) {
                if points.isEmpty {
                    Text(recordedPoints == nil ? "No verified readings have been captured for this drive." : "No verified readings were captured during this benchmark.")
                        .interfaceFont(.callout).foregroundStyle(.secondary).padding(.top, 8)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(recordedPoints == nil ? "Newest first · up to 300 readings in this session." : "Newest first · readings saved with this benchmark in this session.")
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(points.reversed()) { point in
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(point.capturedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute().second().secondFraction(.fractional(3))))
                                            .interfaceFont(.caption.weight(.medium)).monospacedDigit()
                                        Text(point.warningText).interfaceFont(.caption)
                                            .foregroundStyle(point.warning == 0 ? Color.secondary : InterfaceStatusTone.warning.textColor)
                                        measurements(point)
                                        if point.samplingGapBefore {
                                            Label("Sampling gap before this reading", systemImage: "clock.badge.exclamationmark")
                                                .interfaceFont(.caption2).foregroundStyle(.secondary)
                                                .help("A pause, unavailable reading or longer interval between verified samples. This does not establish a hardware fault.")
                                        }
                                    }.accessibilityElement(children: .combine)
                                    Divider()
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(height: min(300, max(100, CGFloat(points.count) * 100 * interfaceScale)))
                        Text("Not reported means the drive did not supply that measurement. Warnings are drive-reported status, not a remaining-life prediction.")
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 8)
                }
            }
        }.padding(14).background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 12))
            .onChange(of: points.map(\.id)) { _, ids in
                if let selectedReading, !ids.contains(selectedReading) { self.selectedReading = nil }
                if let hoveredReading, !ids.contains(hoveredReading) { self.hoveredReading = nil }
            }
    }

    private var temperatureChart: some View {
        let dates = points.map(\.capturedAt)
        let first = dates.min() ?? .distantPast, last = dates.max() ?? first
        let padding = max(1, last.timeIntervalSince(first) * 0.03)
        let temperatures = points.compactMap(\.temperature)
        let low = floor((temperatures.min() ?? 0) / 10) * 10 - 10
        let high = ceil((temperatures.max() ?? 0) / 10) * 10 + 10
        return Chart {
            ForEach(points) { point in
                if let temperature = point.temperature {
                    LineMark(x: .value("Time", point.capturedAt), y: .value("Temperature", temperature),
                        series: .value("Reading segment", point.temperatureSegment.uuidString))
                        .foregroundStyle(InterfaceAccent.color).lineStyle(.init(lineWidth: 2))
                    PointMark(x: .value("Time", point.capturedAt), y: .value("Temperature", temperature))
                        .foregroundStyle(InterfaceAccent.color).symbolSize(12)
                }
            }
            if let reading = displayedReading {
                RuleMark(x: .value("Reading time", reading.capturedAt))
                    .foregroundStyle(.secondary).lineStyle(.init(lineWidth: 1, dash: [4, 3]))
                    .accessibilityHidden(true)
                if let temperature = reading.temperature {
                    PointMark(x: .value("Time", reading.capturedAt), y: .value("Temperature", temperature))
                        .foregroundStyle(InterfaceAccent.color).symbolSize(50).accessibilityHidden(true)
                }
            }
        }
        .chartXScale(domain: first.addingTimeInterval(-padding)...last.addingTimeInterval(padding))
        .chartYScale(domain: min(low, high - 30)...high)
        .chartYAxisLabel { Text("°C").interfaceFont(.caption2) }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine()
                AxisValueLabel {
                    if let value = mark.as(Double.self) { Text(value, format: .number).interfaceFont(.caption2) }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: first == last ? [first] : [first, last]) { mark in
                AxisGridLine()
                AxisValueLabel {
                    if let value = mark.as(Date.self) {
                        Text(value, format: .dateTime.hour().minute().second()).interfaceFont(.caption2)
                    }
                }
            }
        }
        .chartOverlay { chart in
            GeometryReader { geometry in
                if let anchor = chart.plotFrame {
                    let plot = geometry[anchor]
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { phase in
                            let next: UUID?
                            switch phase {
                            case .active(let location): next = reading(at: location, in: plot, chart: chart)
                            case .ended: next = nil
                            }
                            if hoveredReading != next { hoveredReading = next }
                        }
                        .gesture(SpatialTapGesture().onEnded { value in
                            guard let reading = reading(at: value.location, in: plot, chart: chart) else { return }
                            hoveredReading = nil
                            selectedReading = reading
                        })
                }
            }
        }
        .frame(height: 140)
        .accessibilityLabel("Selected-drive temperature, recent readings")
        .help("Point to inspect a reading. Click to keep it selected as new readings arrive.")
    }

    private func reading(at location: CGPoint, in plot: CGRect, chart: ChartProxy) -> UUID? {
        guard plot.contains(location), let date: Date = chart.value(atX: location.x - plot.minX) else { return nil }
        return points.reversed().min {
            abs($0.capturedAt.timeIntervalSince(date)) < abs($1.capturedAt.timeIntervalSince(date))
        }?.id
    }

    private func select(_ index: Int) {
        guard points.indices.contains(index) else { return }
        hoveredReading = nil
        selectedReading = points[index].id
    }

    private func measurements(_ point: DriveHealthTrendPoint) -> some View {
        Text("Temperature: \(temperature(point)) · Spare: \(point.sparePercent.map { "\($0)%" } ?? "Not reported") · Endurance used: \(endurance(point))")
            .interfaceFont(.caption).foregroundStyle(.secondary).monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }
    private func temperature(_ point: DriveHealthTrendPoint) -> String {
        point.temperature.map { $0.formatted(.number.precision(.fractionLength(1))) + " °C" } ?? "Not reported"
    }
    private func endurance(_ point: DriveHealthTrendPoint) -> String {
        point.enduranceUsedPercent.map { "\($0)%\($0 == 255 ? "+" : "")" } ?? "Not reported"
    }
}
