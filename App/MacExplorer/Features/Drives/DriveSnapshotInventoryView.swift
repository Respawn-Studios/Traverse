import LocalStorage
import SwiftUI

struct DriveSnapshotInventoryView: View {
    @ObservedObject var model: ApplicationDriveDetails
    @State private var showsEntries = false

    var body: some View {
        GroupBox("APFS Snapshots") {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        summary
                        Spacer(minLength: 16)
                        checkButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        summary
                        checkButton
                    }
                }
                if let inventory = model.snapshotInventory, !inventory.entries.isEmpty {
                    DisclosureGroup("Snapshot details", isExpanded: $showsEntries) {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(inventory.entries) { entry in
                                DriveSnapshotInventoryRow(entry: entry)
                            }
                        }.padding(.top, 6)
                    }
                }
                if !model.snapshotInventoryNotice.isEmpty {
                    Text(model.snapshotInventoryNotice)
                        .interfaceFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }.accessibilityIdentifier("drive-apfs-snapshots")
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let inventory = model.snapshotInventory {
                let count = inventory.entries.count
                Text(count == 0 ? "No snapshots reported" : "\(count.formatted()) \(count == 1 ? "snapshot" : "snapshots")")
                    .interfaceFont(.headline)
                Text("Checked \(inventory.capturedAt.formatted(date: .abbreviated, time: .standard))")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            } else {
                Text("View the snapshots macOS reports for this volume.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var checkButton: some View {
        if model.isReadingSnapshotInventory {
            Button("Stop", action: model.stopSnapshotInventory)
                .accessibilityLabel("Stop APFS snapshot check")
        } else {
            Button(model.snapshotInventory == nil ? "Check Snapshots" : "Check Again", action: model.checkSnapshotInventory)
                .disabled(!model.canReadSnapshotInventory)
                .accessibilityIdentifier("check-apfs-snapshots")
        }
    }
}

private struct DriveSnapshotInventoryRow: View {
    let entry: APFSSnapshotInventory.Entry

    private var details: String {
        var values = [entry.id.uuidString]
        if let transaction = entry.transaction { values.append("XID \(transaction.formatted())") }
        if entry.isPurgeable == true { values.append("Purgeable") }
        if entry.limitsContainerShrink == true { values.append("Limits container shrink") }
        return values.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.name).interfaceFont(.callout).textSelection(.enabled)
            Text(details).interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}
