import LocalStorage
import SwiftUI

struct DriveAPFSSpaceView: View {
    @ObservedObject var model: ApplicationDriveDetails

    var body: some View {
        GroupBox("APFS Shared Space") {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        summary
                        Spacer(minLength: 16)
                        action
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        summary
                        action
                    }
                }
                if let report = model.apfsSpace {
                    LabeledContent("Container capacity", value: FileSizeText.unsigned(report.containerCapacity))
                    LabeledContent("Volumes in container", value: report.volumeCount.formatted())
                    if let used = report.volumeBytesInUse {
                        LabeledContent("Space used by this volume", value: FileSizeText.unsigned(used))
                    }
                    LabeledContent("Volume quota", value: limitText(report.quota))
                    LabeledContent("Volume reserve", value: limitText(report.reserve))
                    if !report.members.isEmpty { memberList(report.members) }
                }
                if !model.apfsSpaceNotice.isEmpty {
                    Text(model.apfsSpaceNotice).foregroundStyle(.secondary)
                }
            }
            .interfaceFont(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("drive-apfs-space")
    }

    @ViewBuilder private var summary: some View {
        if let report = model.apfsSpace {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(FileSizeText.unsigned(report.sharedFreeBytes)) shared free")
                    .interfaceFont(.headline)
                Text("Checked \(report.capturedAt.formatted(date: .abbreviated, time: .standard))")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("Check container capacity and this volume’s quota and reserve.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var action: some View {
        if model.isReadingAPFSSpace {
            Button("Stop", action: model.stopAPFSSpace)
                .accessibilityLabel("Stop APFS space check")
        } else {
            Button(model.apfsSpace == nil ? "Check Space" : "Check Again", action: model.checkAPFSSpace)
                .disabled(!model.canReadAPFSSpace)
                .accessibilityIdentifier("check-apfs-space")
        }
    }

    private func limitText(_ bytes: UInt64?) -> String {
        guard let bytes else { return "Unreported" }
        return bytes == 0 ? "None" : FileSizeText.unsigned(bytes)
    }

    private func memberList(_ members: [APFSSpaceReport.Member]) -> some View {
        DisclosureGroup("Volumes Sharing This Space") {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(members) { volume in
                        LabeledContent {
                            Text(volume.bytesInUse.map(FileSizeText.unsigned) ?? "Usage unreported")
                                .monospacedDigit()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(volume.name ?? volume.device).lineLimit(1).truncationMode(.middle)
                                    .help(volume.name ?? volume.device)
                                Text(([volume.device] + volume.roles + (volume.isSelectedVolume ? ["Selected"] : []))
                                    .joined(separator: " · "))
                                    .interfaceFont(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }.padding(6)
            }.frame(maxHeight: InterfaceMetrics.points(180))
            Text("The container’s available space is shared. Individual usage figures can overlap.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }.accessibilityIdentifier("drive-apfs-space-members")
    }
}

struct DriveAPFSResizeLimitsView: View {
    @ObservedObject var model: ApplicationDriveDetails

    var body: some View {
        GroupBox("APFS Partition Size") {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack { status; Spacer(minLength: 16); action }
                    VStack(alignment: .leading, spacing: 8) { status; action }
                }
                if let report = model.apfsResizeLimits {
                    size("Current container", report.currentContainerBytes)
                    if report.currentPartitionBytes != report.currentContainerBytes {
                        size("Physical store partition", report.currentPartitionBytes)
                    }
                    size("Minimum based on usage", report.minimumBytes)
                    if let preferred = report.recommendedMinimumBytes { size("Recommended minimum for macOS", preferred) }
                    size("Maximum based on partition map", report.maximumBytes)
                }
                if !model.apfsResizeLimitsNotice.isEmpty {
                    Text(model.apfsResizeLimitsNotice).foregroundStyle(.secondary)
                }
            }
            .interfaceFont(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("drive-apfs-resize-limits")
    }

    private var status: some View {
        Text(model.apfsResizeLimits.map { report in
            "Checked \(report.capturedAt.formatted(date: .abbreviated, time: .standard))"
        } ?? "Check the size range reported by macOS.")
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var action: some View {
        if model.isReadingAPFSResizeLimits {
            Button("Stop", action: model.stopAPFSResizeLimits).accessibilityLabel("Stop APFS resize limits check")
        } else {
            Button(model.apfsResizeLimits == nil ? "Check Resize Limits" : "Check Again", action: model.checkAPFSResizeLimits)
                .disabled(!model.canReadAPFSResizeLimits)
                .accessibilityIdentifier("check-apfs-resize-limits")
        }
    }

    private func size(_ title: String, _ bytes: UInt64) -> some View {
        LabeledContent(title, value: FileSizeText.unsigned(bytes))
    }
}
