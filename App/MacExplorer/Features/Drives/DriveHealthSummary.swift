import LocalStorage
import SwiftUI

/// The same selected-drive facts stay visible across Overview, Health and
/// Benchmark. No view appearance or disclosure performs a device query.
struct DriveHealthSummary: View {
    private struct Reading {
        let target: ManagedVolume?
        let title: String
        let warning: Bool
        let stale: Bool
        let values: NVMeHealthMeasurements?
        let date: Date?
        let notice: String
        let reason: String?
        let canMonitor: Bool

        @MainActor init(_ model: ApplicationDriveDetails) {
            target = model.target
            stale = model.healthIsStale
            title = model.healthDisplayTitle
            warning = model.healthNeedsAttention
            values = model.healthMeasurements; date = model.lastHealthDate; notice = model.healthNotice
            reason = model.healthReaderUnavailableReason
            canMonitor = model.canSelectLiveHealth
        }
    }
    private let reading: Reading
    private let model: ApplicationDriveDetails
    @ObservedObject var settings: BrowserSettings
    let copyReading: () -> Void

    init(model: ApplicationDriveDetails, settings: BrowserSettings, copyReading: @escaping () -> Void) {
        self.model = model; self.settings = settings; self.copyReading = copyReading
        reading = Reading(model)
    }

    private var showsCurrentTarget: Bool { model.target == reading.target }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AdaptiveToolColumns(minimumWidth: 520) {
                HStack(spacing: 10) {
                    Label("SMART", systemImage: "heart.text.clipboard").interfaceFont(.headline)
                        .help("Drive-reported health measurements, such as temperature and endurance. Availability depends on the drive and enclosure.")
                    Text(reading.title)
                        .interfaceFont(.caption).foregroundStyle(reading.warning ? InterfaceStatusTone.warning.textColor : Color.secondary)
                        .lineLimit(2)
                        .help("A dated reading from the drive. No warning reported does not predict future reliability.")
                }
            } trailing: {
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    Toggle("Live", isOn: Binding(get: {
                        reading.canMonitor && settings.driveHealthLiveUpdatesSelected
                    }, set: {
                        if showsCurrentTarget && model.canSelectLiveHealth { settings.setDriveHealthLiveUpdates($0) }
                    })).toggleStyle(.switch).controlSize(.small)
                        .disabled(!reading.canMonitor)
                        .help(reading.reason ?? (DriveHealthFeature.liveUpdatesAvailable(for: reading.target)
                            ? DriveHealthFeature.liveUpdatesHelp : "Live monitoring currently supports internal drives. Use Read SMART now for a single reading."))
                    Picker("Update interval", selection: $settings.driveHealthIntervalSeconds) {
                        ForEach([1, 2, 5, 10, 30, 60], id: \.self) { Text("\($0) s").tag($0) }
                    }.labelsHidden().frame(width: 76)
                        .disabled(!reading.canMonitor)
                        .accessibilityLabel("SMART update interval")
                    Self.readButton(model, showsTitle: false)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) { metricCards }
                VStack(spacing: 10) { metricCards }
            }
            // A new device must never animate the previous device's numeric
            // values into its empty/loading state. Same-device readings still
            // use the shared metric card's optional number transition.
            .id(reading.target?.id)
            if let date = reading.date {
                HStack(spacing: 8) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let relative = Self.readingAge(date, relativeTo: context.date)
                        Text("\(reading.stale ? "Last verified reading" : "Updated") \(relative)")
                            .foregroundStyle(.secondary).monospacedDigit()
                            .help(date.formatted(date: .abbreviated, time: .standard))
                    }
                    Spacer(minLength: 0)
                    Button("Copy SMART Reading", systemImage: "doc.on.doc") {
                        if showsCurrentTarget && model.lastHealthDate == date { copyReading() }
                    }
                        .help("Copies the displayed reading without device names or paths.")
                }
                .interfaceFont(.caption)
            } else {
                Text(reading.reason ?? "SMART availability depends on the drive and enclosure.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            if !reading.notice.isEmpty {
                Text(reading.notice).interfaceFont(.caption).foregroundStyle(.secondary)
            }
        }.padding(14)
            .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .contain)
    }

    @MainActor static func readingAge(_ date: Date, relativeTo now: Date) -> String {
        // A one-second poll can finish a little late. Keep the same recent
        // label through that boundary and format older readings against the tick.
        if now.timeIntervalSince(date) < 3 { return "just now" }
        return ageFormatter.localizedString(for: date, relativeTo: now)
    }

    @MainActor private static let ageFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .numeric
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    /// Keep the same native control and label width across the delayed
    /// feedback threshold in both Details and the drive workspace.
    @MainActor static func readButton(_ model: ApplicationDriveDetails, showsTitle: Bool) -> some View {
        let target = model.target
        let offersStop = model.healthFeedbackTitle != nil
        let title = offersStop ? "Stop" : "Read SMART"
        let symbol = offersStop ? "stop.fill" : "arrow.clockwise"
        return Button {
            guard model.target == target, (model.healthFeedbackTitle != nil) == offersStop else { return }
            if offersStop { model.stopHealthCheck(interrupt: true) }
            else { model.checkHardwareHealth() }
        } label: {
            let label = Label(title, systemImage: symbol)
            if showsTitle {
                Label("Read SMART", systemImage: "arrow.clockwise").hidden().accessibilityHidden(true)
                    .overlay { label }
            } else { label.labelStyle(.iconOnly).frame(width: 16) }
        }
        .disabled(offersStop ? model.healthIsStopping : !model.canCheckHealth)
        .help(offersStop ? "Stop this hardware check" : (model.healthReaderUnavailableReason ?? "Read SMART now"))
        .accessibilityLabel(offersStop ? "Stop hardware check" : "Read SMART now")
    }

    @ViewBuilder private var metricCards: some View {
        DriveMetricCard(title: "Temperature", value: reading.values?.temperatureCelsius.map {
            $0.formatted(.number.precision(.fractionLength(0))) + " °C"
        } ?? "—", symbol: "thermometer.medium", progress: nil, settings: settings)
            .help("The drive's composite temperature. It may combine several components rather than identify one sensor.")
        DriveMetricCard(title: "Spare capacity", value: reading.values?.availableSparePercent.map { "\($0)%" } ?? "—",
            symbol: "externaldrive", progress: reading.values?.availableSparePercent.map { Double($0) / 100 }, settings: settings)
            .help("The drive's remaining spare capacity. This is different from free space for your files.")
        DriveMetricCard(title: "Endurance used", value: reading.values.map { "\($0.percentageUsed)%\($0.percentageUsed == 255 ? "+" : "")" } ?? "—",
            symbol: "gauge.with.dots.needle.50percent", progress: reading.values.map { min(1, Double($0.percentageUsed) / 100) }, settings: settings)
            .help("The manufacturer's estimate of endurance used. It can exceed 100% and does not predict remaining life.")
    }
}
