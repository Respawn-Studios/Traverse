import SwiftUI
@_spi(ApplicationOwnership) import LocalStorage

struct ICloudVersionDetailsView: View {
    @ObservedObject var model: FilePropertiesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.cloudVersions {
            case .checking:
                Button("Stop Checking Versions", action: model.stopCheckingICloudVersions)
            case .stopping:
                Text("Stopping version check…").interfaceFont(.caption).foregroundStyle(.secondary)
            default:
                Button("Check iCloud Versions", action: model.checkICloudVersions)
                    .disabled(!model.canCheckICloudVersions)
                    .help("Read the version details already available to macOS.")
                    .accessibilityIdentifier("properties-icloud-versions")
            }
            switch model.cloudVersions {
            case .unavailable:
                Text("Version details are unavailable. Use Check Availability to refresh the file’s status.")
            case .reported(.noConflictReported):
                Text("macOS no longer reports a conflict for this file.")
            case .reported(.reported(let current, let earlier, let conflicts, let hasConflicts, let isPartial)):
                if let current {
                    LabeledContent("Current version", value: description(current)).accessibilityElement(children: .combine)
                }
                if hasConflicts && conflicts.isEmpty {
                    Text("macOS reports a conflict. No alternative version details are available on this Mac.")
                }
                ForEach(Array(conflicts.enumerated()), id: \.offset) { entry in
                    LabeledContent("Conflicting version \(entry.offset + 1)", value: description(entry.element))
                        .accessibilityElement(children: .combine)
                }
                ForEach(Array(earlier.enumerated()), id: \.offset) { entry in
                    LabeledContent("Earlier version \(entry.offset + 1)", value: description(entry.element))
                        .accessibilityElement(children: .combine)
                }
                if !hasConflicts && earlier.isEmpty { Text("macOS reported no earlier versions on this Mac.") }
                if isPartial { Text("Additional versions were reported.") }
            default: EmptyView()
            }
            if model.showsOnlineICloudHistory { onlineVersions }
        }
        .interfaceFont(.caption)
    }

    @ViewBuilder private var onlineVersions: some View {
        switch model.onlineCloudVersions {
        case .checking:
            Button("Stop Checking Online Versions", action: model.stopCheckingICloudVersions)
        case .stopping:
            Text("Stopping online version check…").foregroundStyle(.secondary)
        default:
            Button("Check iCloud for Earlier Versions", action: model.checkICloudOnlineVersions)
                .disabled(!model.canCheckOnlineICloudHistory)
                .help("Ask iCloud for additional version dates without downloading file contents.")
                .accessibilityIdentifier("properties-icloud-online-versions")
        }
        switch model.onlineCloudVersions {
        case .unavailable:
            Text("iCloud version details are unavailable. Check Availability, then try again.")
        case .reported(let report):
            if report.earlier.isEmpty { Text("iCloud reported no additional earlier versions.") }
            ForEach(Array(report.earlier.enumerated()), id: \.offset) { entry in
                LabeledContent("Online version \(entry.offset + 1)", value: description(entry.element))
                    .accessibilityElement(children: .combine)
            }
            if report.isPartial { Text("Additional online versions were reported.") }
        default: EmptyView()
        }
    }

    private func description(_ version: ICloudVersionReport.Version) -> String {
        let date = version.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Date unavailable"
        let availability = version.hasLocalContents ? "On this Mac" : "Contents unavailable locally"
        return [date, availability, version.originatorName].compactMap { $0 }.joined(separator: " · ")
    }
}
