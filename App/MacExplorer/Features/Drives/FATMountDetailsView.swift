import LocalStorage
import SwiftUI

struct FATMountDetailsView: View {
    let mount: VolumeInspection.FATMount
    let canShowInFinder: Bool
    let showInFinder: () -> Void

    var body: some View {
        GroupBox("FAT volume capabilities reported by macOS") {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Filesystem", value: mount.usesFSKit ? "FAT via FSKit" : "FAT")
                LabeledContent("Exclusive rename", value: reported(mount.exclusiveRename))
                    .help("Whether macOS reports support for renaming into a vacant name without replacing an existing file.")
                LabeledContent("Set file permissions", value: reported(mount.posixPermissions))
                LabeledContent("Extended access control", value: reported(mount.extendedSecurity))
                Text("Use Finder to copy files onto this FAT volume.")
                    .interfaceFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Show Volume in Finder", action: showInFinder)
                    .disabled(!canShowInFinder)
                    .accessibilityIdentifier("show-fat-volume-in-finder")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func reported(_ available: Bool?) -> String {
        guard let available else { return "Not reported" }
        return available ? "Reported supported" : "Reported unavailable"
    }
}
