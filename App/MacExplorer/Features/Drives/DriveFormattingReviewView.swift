import ExplorerCore
import SwiftUI

struct DriveFormattingReviewView: View {
    private static let formatGuide = URL(string: "https://support.apple.com/guide/disk-utility/file-system-formats-dsku19ed921c/mac")!
    let review: DriveFormattingReview
    @ObservedObject var model: ApplicationDriveManagement
    @ObservedObject var settings: BrowserSettings
    @State private var copied = false
    @State private var showsAllVolumes = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label("Review Format", systemImage: "externaldrive").interfaceFont(.title2.bold())
                    target
                    if review.node.kind != .volume { volumes }
                    Text("Erasing storage removes its files. Back up anything you need before using Erase in Disk Utility.")
                        .foregroundStyle(.secondary)
                    formats
                    if model.isCheckingFormatReview(review) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Checking the selected storage…")
                        }
                    } else if !model.isCurrentFormatReview(review) {
                        Label("The storage selection or its details changed. Close this review and refresh Devices.", systemImage: "info.circle")
                    } else if !model.diskUtilityNotice.isEmpty {
                        Label(model.diskUtilityNotice, systemImage: "info.circle")
                    }
                }
                .interfaceFont(.callout)
                .padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(idealHeight: review.node.kind == .volume ? 405 : 500, maxHeight: 580)
            Divider()
            HStack {
                Button(copied ? "Identifier Copied" : "Copy Identifier") { copied = model.copyFormatIdentifier(review) }
                    .disabled(review.identifier == nil || !model.isCurrentFormatReview(review))
                Spacer()
                Button("Close") { model.dismissFormatReview(review) }.keyboardShortcut(.cancelAction)
                Button("Open Disk Utility…") { model.continueFormatReview(review) }
                    .buttonStyle(.borderedProminent).disabled(!model.isCurrentFormatReview(review))
            }.padding(20)
        }
        .frame(width: min(760, 560 * settings.interfaceSize.scale))
    }

    private var target: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                LabeledContent("Storage", value: review.node.name)
                LabeledContent("Device identifier", value: review.identifier ?? "Not reported").monospacedDigit().textSelection(.enabled)
                LabeledContent("Scope", value: review.scope)
                if review.node.kind != .device { LabeledContent("Device", value: review.root.name) }
                if let capacity = review.node.capacity {
                    LabeledContent(review.node.sharesContainerSpace ? "Shared capacity" : "Capacity", value: FileSizeText.string(Int64(capacity)))
                }
                LabeledContent("Current filesystem", value: review.fileSystem)
                LabeledContent("Device partition map", value: review.partitionScheme)
                if let protection = review.protection { Label(protection, systemImage: "lock.shield") }
                if review.node.fields.writable == false { Label("Read-only media", systemImage: "lock") }
                if !review.node.relationshipVerified { Label("macOS hasn’t confirmed the storage relationship", systemImage: "info.circle") }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
    }

    private var formats: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Choose a filesystem in Disk Utility").interfaceFont(.headline)
            Text("APFS for current Macs. ExFAT for Mac and Windows. Use MS-DOS (FAT) when an older device specifically requires FAT.")
                .foregroundStyle(.secondary)
            if review.node.kind == .device {
                Text("Disk Utility’s Scheme setting applies to the entire device and its volumes.")
                    .foregroundStyle(.secondary)
            }
            Link("Disk Utility format guide", destination: Self.formatGuide)
        }
    }

    private var volumes: some View {
        let reported = review.impact.volumes
        let visible = showsAllVolumes ? reported[...] : reported.prefix(4)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Volumes in this selection").interfaceFont(.headline)
            if reported.isEmpty { Text("No child volumes reported").foregroundStyle(.secondary) }
            ForEach(visible) { volume in
                LabeledContent(volume.name, value: volume.deviceName).accessibilityElement(children: .combine)
            }
            if reported.count > 4 {
                Button(showsAllVolumes ? "Show Fewer Volumes" : "Show \(reported.count - 4) More Volumes") {
                    showsAllVolumes.toggle()
                }.buttonStyle(.link)
            }
            if review.impact.graphHasGaps {
                Label("macOS returned an incomplete storage map.", systemImage: "info.circle").foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
