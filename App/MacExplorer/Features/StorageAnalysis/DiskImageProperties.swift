import ExplorerCore
@_spi(ApplicationOwnership) import DiskImages
@_spi(ApplicationOwnership) import LocalStorage
import SwiftUI

struct DiskImageProperties: View {
    private enum Phase {
        case idle, reading, checked(RawDiskImageLayout), checkedVHDX(VHDXDiskImage), unavailable(String)
    }
    private enum APFSCheck: Equatable { case idle, checking, stopping, stopped, passed, incomplete, unavailable(String) }
    private static let opticalGapNote = "Areas outside the checked partitions can overlap the ISO 9660 volume."

    let source: FilePropertiesModel.DiskImageSource
    let read: @MainActor (FilePropertiesModel.DiskImageSource) async throws -> RawDiskImageLayout
    let readVHDX: @MainActor (FilePropertiesModel.DiskImageSource) async throws -> VHDXDiskImage
    let readVHDXLayout: @MainActor (FilePropertiesModel.DiskImageSource, VHDXDiskImage) async throws -> RawDiskImageLayout
    let hasAPFSVerificationStorage: Bool
    let verifyAPFS: @MainActor (FilePropertiesModel.DiskImageSource, RawDiskImageLayout, Int?, VHDXDiskImage?) async throws -> Bool
    let copyReport: ((String) -> Void)?
    @State private var request: UUID?
    @State private var phase = Phase.idle
    @State private var selectedPartition: Int?
    @State private var showsUnallocatedRanges = false
    @State private var guestMetadata: VHDXDiskImage?
    @State private var apfsCheck = APFSCheck.idle
    @State private var apfsTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Disk Image").interfaceFont(.headline)
                Spacer()
                if case .reading = phase {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking disk image")
                    Button("Stop") {
                        request = nil
                        phase = guestMetadata.map(Phase.checkedVHDX) ?? .idle
                        guestMetadata = nil
                    }
                } else {
                    if case .checked(let layout) = phase, layout.scheme != .unrecognized, let copyReport {
                        Button("Copy Layout") { copyReport(layoutReport(layout)) }
                            .disabled(apfsTask != nil)
                    }
                    Button(request == nil ? (source.isVHDX ? "Check Metadata" : "Check Layout") : "Check Again") {
                        selectedPartition = nil
                        showsUnallocatedRanges = false
                        guestMetadata = nil
                        apfsCheck = .idle
                        phase = .reading
                        request = UUID()
                    }.accessibilityIdentifier("properties-check-disk-image").disabled(apfsTask != nil)
                }
            }
            switch phase {
            case .idle:
                Text(source.isVHDX ? "Read the virtual disk’s capacity and sector sizes." : "Read the layout without mounting the image.")
                    .foregroundStyle(.secondary)
            case .reading:
                Text(source.isVHDX && guestMetadata == nil ? "Checking VHDX metadata…" : "Reading partition and filesystem headers…")
                    .foregroundStyle(.secondary)
            case .unavailable(let reason):
                if let guestMetadata { vhdxFacts(guestMetadata) }
                Text(reason).foregroundStyle(.secondary)
            case .checkedVHDX(let facts):
                vhdxFacts(facts)
                if facts.canInspectGuestLayout && VHDXDiskImage.supportsRawCopy(source.entry) {
                    Button("Check Guest Layout") {
                        guestMetadata = facts
                        selectedPartition = nil
                        phase = .reading
                        request = UUID()
                    }.accessibilityIdentifier("properties-check-vhdx-guest-layout")
                }
            case .checked(let layout):
                if let guestMetadata {
                    vhdxFacts(guestMetadata)
                    Text("Guest Layout").interfaceFont(.headline)
                }
                if layout.imageFormat == .udif {
                    Text("UDIF disk image · \(FileSizeText.unsigned(layout.byteCount)) expanded").foregroundStyle(.secondary)
                }
                if layout.imageFormat == .qcow2 {
                    Text("QCOW2 disk image · \(FileSizeText.unsigned(layout.byteCount)) virtual capacity").foregroundStyle(.secondary)
                }
                if let identity = layout.fixedVHDIdentifier {
                    Text("Fixed VHD · \(FileSizeText.unsigned(layout.byteCount)) disk capacity").foregroundStyle(.secondary)
                    Text("VHD identifier \(identity.uuidString)").interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                let scheme = schemeName(layout)
                Text(layout.logicalSectorBytes.map { "\(scheme) · \($0) bytes per sector" } ?? scheme).foregroundStyle(.secondary)
                if !source.isVHDX || guestMetadata?.allocation == .fixed {
                    if layout.canVerifyAPFSImage && (layout.imageFormat == .raw && !source.isVHDX || hasAPFSVerificationStorage) {
                        apfsVerification(for: layout, partition: nil)
                    } else if hasAPFSVerificationStorage, let selectedPartition, layout.canVerifyAPFSPartition(selectedPartition) {
                        apfsVerification(for: layout, partition: selectedPartition)
                    }
                }
                if let guid = layout.diskGUID {
                    Text("Disk GUID \(guid.uuidString)").interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let volume = layout.opticalVolume {
                    LabeledContent("ISO 9660", value: FileSizeText.unsigned(volume.capacity))
                    if let name = volume.name {
                        Text("Volume label: \(name)").interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                    let blocks = "\(volume.blockBytes.formatted()) bytes per block"
                    let observation = volume.volumeSetSize > 1 ? "\(blocks) · Disc \(volume.number) of \(volume.volumeSetSize)" : blocks
                    Text(observation).interfaceFont(.caption).foregroundStyle(.secondary)
                } else if layout.partitions.isEmpty, layout.scheme != .unrecognized {
                    Text("No partitions reported.").foregroundStyle(.secondary)
                }
                if layout.hasUnverifiedEmbeddedMap {
                    Text("A separate disk layout could not be verified.").interfaceFont(.caption).foregroundStyle(.secondary)
                }
                if layout.hasUnverifiedExtendedPartition {
                    Text("The extended partition’s logical layout couldn’t be verified.").interfaceFont(.caption).foregroundStyle(.secondary)
                }
                let showsMap = [.guid, .masterBootRecord, .applePartitionMap].contains(layout.scheme) && !layout.partitions.isEmpty
                if showsMap {
                    partitionMap(for: layout).disabled(apfsTask != nil)
                }
                if let container = layout.extendedMBRContainer {
                    LabeledContent("Extended MBR container", value: "Primary slot \(container.primarySlot)")
                        .interfaceFont(.caption)
                    Text("Byte \(container.bytes.lowerBound.formatted()) to before \(container.bytes.upperBound.formatted())")
                        .interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let gaps = unallocatedLayoutRanges(layout), !gaps.ranges.isEmpty {
                    unallocatedRanges(gaps.ranges, title: gaps.title)
                }
                let shown = showsMap ? layout.partitions.filter { $0.id == selectedPartition } : layout.partitions
                ForEach(shown) { partition in
                    VStack(alignment: .leading, spacing: 3) {
                        LabeledContent(layout.scheme == .volumeOnly ? name(of: partition.kind) : "Partition \(partition.id) · \(name(of: partition.kind))",
                            value: FileSizeText.unsigned(partition.bytes.upperBound - partition.bytes.lowerBound))
                        if showsMap {
                            LabeledContent("Byte range", value: "\(partition.bytes.lowerBound.formatted()) to before \(partition.bytes.upperBound.formatted())")
                                .interfaceFont(.caption).textSelection(.enabled)
                        }
                        if let entry = partition.guidEntry {
                            if let name = entry.name {
                                LabeledContent("Partition name") { Text(verbatim: name) }.interfaceFont(.caption)
                            }
                            Text("Partition GUID \(entry.identity.uuidString)")
                                .interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            if partition.kind == .other {
                                Text("Type GUID \(entry.type.uuidString)")
                                    .interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        if let header = partition.apfsHeader {
                            Text("APFS blocks of \(header.blockBytes) bytes · \(FileSizeText.unsigned(header.capacity)) declared")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            if let uuid = header.uuid {
                                Text("Container UUID \(uuid.uuidString)")
                                    .interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            if let checkpoint = header.checkpoint {
                                let references = checkpoint.volumeReferences == 1
                                    ? "1 volume reference" : "\(checkpoint.volumeReferences.formatted()) volume references"
                                Text("Checked checkpoint descriptor \(checkpoint.transaction.formatted()) · \(references)")
                                    .interfaceFont(.caption).foregroundStyle(.secondary)
                                apfsVolumeFacts(header.volumes, count: checkpoint.volumeReferences)
                            }
                        } else if partition.kind == .apfs {
                            Text("APFS container header unavailable").interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        if let boot = partition.fat16BootRecord ?? partition.fat32BootRecord {
                            let fileSystem = partition.fat16BootRecord != nil ? "FAT16" : "FAT32"
                            Text("\(fileSystem) clusters of \(boot.clusterBytes) bytes · \(FileSizeText.unsigned(boot.capacity)) declared")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            if let label = boot.volumeLabel {
                                Text("Boot label: \(label)").interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                            switch boot.allocationCheck {
                            case .success(let allocation):
                                let free = FileSizeText.unsigned(allocation.freeBytes)
                                Text(allocation.checkedMirror ? "\(free) free in matching FATs" : "\(free) free in the active FAT")
                                    .interfaceFont(.caption).foregroundStyle(.secondary)
                                if allocation.badClusters > 0 {
                                    Text("Bad clusters in FAT: \(allocation.badClusters.formatted())")
                                        .interfaceFont(.caption).foregroundStyle(.secondary)
                                }
                            case .failure(let issue):
                                Text(allocationMessage(for: issue)).interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                        } else if partition.kind == .fat16 || partition.kind == .fat32 {
                            Text("\(name(of: partition.kind)) boot geometry unavailable").interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        if let boot = partition.exFATBootRecord {
                            Text("exFAT clusters of \(boot.clusterBytes) bytes · \(FileSizeText.unsigned(boot.capacity)) declared")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            if let metadata = boot.rootMetadata {
                                if let label = metadata.volumeLabel {
                                    Text("Volume label: \(label)").interfaceFont(.caption).foregroundStyle(.secondary)
                                }
                                Text("\(FileSizeText.unsigned(metadata.freeBytes)) free in allocation bitmap · Case table checked")
                                    .interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                            if boot.reportsMediaFailure {
                                Label("Boot header reports media failure", systemImage: "exclamationmark.triangle")
                                    .interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                            if boot.markedDirty {
                                Text("Boot header marks the volume as dirty").interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let boot = partition.ntfsBootRecord {
                            Text("NTFS clusters of \(boot.clusterBytes) bytes · \(FileSizeText.unsigned(boot.capacity)) declared")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            Text("\(boot.fileRecordBytes) bytes per file record · \(boot.indexRecordBytes) bytes per index record")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            if let metadata = boot.volumeMetadata {
                                Text("NTFS \(metadata.majorVersion).\(metadata.minorVersion) · Volume records agree")
                                    .interfaceFont(.caption).foregroundStyle(.secondary)
                                if let label = metadata.label {
                                    Text("Volume label \(label)").interfaceFont(.caption).foregroundStyle(.secondary)
                                }
                                if metadata.markedDirty {
                                    Label("NTFS volume is marked dirty", systemImage: "exclamationmark.triangle")
                                        .interfaceFont(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if let header = partition.hfsVolumeHeader {
                            let format = header.format == .hfsPlus ? "HFS+" : "HFSX"
                            Text("\(format) allocation blocks of \(header.blockBytes) bytes · \(FileSizeText.unsigned(header.capacity)) declared")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            let reportedFree = FileSizeText.unsigned(header.reportedFreeBytes)
                            Text(header.reportsJournal ? "\(reportedFree) reported free · Journaled" : "\(reportedFree) reported free")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            if let comparison = header.catalogComparison {
                                let mode = comparison == .caseSensitive ? "Case-sensitive" : "Case-insensitive"
                                LabeledContent("Catalog names", value: mode).interfaceFont(.caption)
                            }
                            if let catalog = header.checkedCatalog {
                                LabeledContent("Volume label", value: catalog.volumeLabel)
                                    .interfaceFont(.caption).textSelection(.enabled)
                                let files = catalog.fileCount == 1 ? "1 file" : "\(catalog.fileCount.formatted()) files"
                                Text("Checked catalog · \(files)").interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let header = partition.ext4Superblock {
                            if let label = header.volumeLabel {
                                Text("Volume label \(label)").interfaceFont(.caption).textSelection(.enabled)
                            }
                            if let uuid = header.uuid {
                                Text("Volume UUID \(uuid.uuidString)").interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            Text("ext4 blocks of \(header.blockBytes) bytes · \(FileSizeText.unsigned(header.capacity)) declared")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            let reportedFree = FileSizeText.unsigned(header.reportedFreeBytes)
                            Text(header.reportsJournal ? "\(reportedFree) reported free · Journaled" : "\(reportedFree) reported free")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                            if header.reportsErrors || header.needsJournalRecovery {
                                Label(header.reportsErrors ? "Superblock reports errors" : "Superblock marks journal recovery needed",
                                      systemImage: "exclamationmark.triangle").interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                            if header.markedReadOnly {
                                Text("Superblock marks the volume read-only").interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.accessibilityElement(children: .combine)
                }
            }
        }
        .task(id: request) {
            guard let token = request else { return }
            do {
                if source.isVHDX, guestMetadata == nil {
                    let result = try await readVHDX(source)
                    guard !Task.isCancelled, request == token else { return }
                    phase = .checkedVHDX(result)
                    return
                }
                let result = if let guestMetadata { try await readVHDXLayout(source, guestMetadata) }
                    else { try await read(source) }
                guard !Task.isCancelled, request == token else { return }
                selectedPartition = result.partitions.first?.id
                phase = .checked(result)
            } catch {
                guard !Task.isCancelled, request == token else { return }
                phase = .unavailable(message(for: error))
            }
        }
        .onChange(of: selectedPartition) { apfsCheck = .idle }
        .onDisappear { apfsTask?.cancel() }
    }

    private func apfsVerification(for layout: RawDiskImageLayout, partition: Int?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if apfsTask != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking APFS image")
                    Button("Stop") {
                        apfsCheck = .stopping
                        apfsTask?.cancel()
                    }.disabled(apfsCheck == .stopping)
                } else {
                    Button("Verify APFS") { startAPFSCheck(layout, partition: partition) }
                        .accessibilityIdentifier("properties-verify-apfs-image")
                }
            }
            let status = switch apfsCheck {
            case .idle:
                if let partition { "Check partition \(partition) without mounting. Uses temporary local storage." }
                else if layout.imageFormat != .raw || source.isVHDX { "Check the guest filesystem without mounting. Uses temporary local storage." }
                else { "Check the filesystem in this image without mounting it." }
            case .checking: "Checking the APFS image…"
            case .stopping: "Stopping the APFS check…"
            case .stopped: "APFS check stopped."
            case .passed: "macOS verified this APFS image without warnings."
            case .incomplete: "macOS could not verify this APFS image."
            case .unavailable(let reason): reason
            }
            Text(status).interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func startAPFSCheck(_ layout: RawDiskImageLayout, partition: Int?) {
        guard apfsTask == nil, partition.map(layout.canVerifyAPFSPartition) ?? layout.canVerifyAPFSImage else { return }
        let vhdx = guestMetadata
        apfsCheck = .checking
        apfsTask = Task { @MainActor in
            defer { apfsTask = nil }
            do {
                let passed = try await verifyAPFS(source, layout, partition, vhdx)
                apfsCheck = Task.isCancelled ? .stopped : passed ? .passed : .incomplete
            } catch {
                apfsCheck = Task.isCancelled ? .stopped : .unavailable(message(for: error))
            }
        }
    }

    private func vhdxFacts(_ facts: VHDXDiskImage) -> some View {
        let title = switch facts.allocation {
        case .fixed: "Fixed VHDX"
        case .dynamic: "Dynamic VHDX"
        case .differencing: "Differencing VHDX"
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            LabeledContent("Virtual capacity", value: FileSizeText.unsigned(facts.capacity))
            LabeledContent("Logical sector", value: "\(facts.logicalSectorBytes.formatted()) bytes")
            LabeledContent("Physical sector", value: "\(facts.physicalSectorBytes.formatted()) bytes")
            LabeledContent("Payload block", value: FileSizeText.unsigned(UInt64(facts.blockBytes)))
            Text("Virtual disk ID \(facts.diskID.uuidString)").interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if facts.validHeaderCopies == 1 || facts.agreeingRegionCopies == 1 {
                Label("Some redundant metadata could not be verified.", systemImage: "exclamationmark.triangle")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func partitionMap(for layout: RawDiskImageLayout) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.12)).accessibilityHidden(true)
                    ForEach(layout.partitions) { partition in
                        let available = geometry.size.width
                        let start = available * CGFloat(partition.bytes.lowerBound) / CGFloat(layout.byteCount)
                        let end = available * CGFloat(partition.bytes.upperBound) / CGFloat(layout.byteCount)
                        let width = max(0, end - start), active = selectedPartition == partition.id
                        let tint = partition.kind == .freeSpace ? Color.secondary : InterfaceAccent.color
                        let title = partitionChoice(partition)
                        Button { selectedPartition = partition.id } label: {
                            ZStack {
                                Rectangle().fill(tint.opacity(active ? 0.3 : 0.15))
                                Rectangle().strokeBorder(tint.opacity(active ? 0.9 : 0.45), lineWidth: active ? 2 : 1)
                                if width >= InterfaceMetrics.points(112) {
                                    Text(verbatim: partitionLabel(partition))
                                        .interfaceFont(.caption).lineLimit(1).padding(.horizontal, 5)
                                }
                            }.frame(width: width).contentShape(Rectangle())
                        }.buttonStyle(.plain).offset(x: start)
                            .accessibilityLabel(title).accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityValue(active ? "Selected" : "")
                            .help(title)
                    }
                }.clipShape(.rect(cornerRadius: 5))
            }.frame(height: InterfaceMetrics.points(24)).environment(\.layoutDirection, .leftToRight)
                .accessibilityElement(children: .contain).accessibilityLabel("Disk image partition map")
            if layout.partitions.count > 1 {
                Picker("Inspect Partition", selection: $selectedPartition) {
                    ForEach(layout.partitions) { partition in
                        Text(verbatim: partitionChoice(partition)).tag(Optional(partition.id))
                    }
                }.pickerStyle(.menu)
            }
            Text(layout.opticalVolume == nil
                 ? "Gray areas are outside the checked partition ranges and can contain partition tables or other data."
                 : Self.opticalGapNote)
                .interfaceFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func unallocatedRanges(_ ranges: [Range<UInt64>], title: String) -> some View {
        let bytes = ranges.reduce(UInt64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
        let size = FileSizeText.unsigned(bytes)
        return VStack(alignment: .leading, spacing: 6) {
            Button { showsUnallocatedRanges.toggle() } label: {
                HStack {
                    Label(title, systemImage: showsUnallocatedRanges ? "chevron.down" : "chevron.right")
                    Spacer()
                    Text(size).monospacedDigit()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(title)
                .accessibilityValue(size + (showsUnallocatedRanges ? ", Expanded" : ", Collapsed"))
            if showsUnallocatedRanges {
                Text("The partition map reports these gaps. They may contain old data.")
                    .foregroundStyle(.secondary)
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(ranges, id: \.self) { range in
                        LabeledContent {
                            Text(FileSizeText.unsigned(range.upperBound - range.lowerBound)).monospacedDigit()
                        } label: {
                            Text("Byte \(range.lowerBound.formatted()) to before \(range.upperBound.formatted())")
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }.interfaceFont(.caption)
    }

    private func partitionChoice(_ partition: RawDiskImageLayout.Partition) -> String {
        "Partition \(partition.id) · \(partitionLabel(partition))"
    }

    private func partitionLabel(_ partition: RawDiskImageLayout.Partition) -> String {
        partition.guidEntry?.name ?? partition.exFATBootRecord?.rootMetadata?.volumeLabel
            ?? partition.fat32BootRecord?.volumeLabel ?? partition.fat16BootRecord?.volumeLabel
            ?? name(of: partition.kind)
    }

    @ViewBuilder private func apfsVolumeFacts(_ volumes: [RawDiskImageLayout.Container.Volume]?, count: Int) -> some View {
        if let volumes {
            ForEach(volumes) { volume in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: volume.name ?? "APFS volume \(volume.id + 1)")
                    let caseBehavior = volume.caseSensitive ? "Case-sensitive" : "Case-insensitive"
                    let role = apfsRoleName(volume.role).map { "\($0) · " } ?? ""
                    Text("\(role)\(caseBehavior) · \(volume.reportedFiles.formatted()) reported files · \(volume.reportedSnapshots.formatted()) reported snapshots")
                        .foregroundStyle(.secondary)
                    if let flags = volume.encryptionFlags {
                        let description = switch flags {
                        case .unencrypted: "Volume header reports unencrypted"
                        case .volumeKey: "Volume header reports volume-key encryption"
                        case .inconsistent: "Volume header reports inconsistent encryption flags"
                        }
                        Text(description).foregroundStyle(.secondary)
                    }
                    if let space = volume.space {
                        let allocation = [
                            "\(FileSizeText.unsigned(space.allocatedBytes)) reported allocated",
                            space.reserveBytes > 0 ? "\(FileSizeText.unsigned(space.reserveBytes)) reserve" : nil,
                            space.quotaBytes > 0 ? "\(FileSizeText.unsigned(space.quotaBytes)) quota" : nil
                        ].compactMap { $0 }.joined(separator: " · ")
                        Text(verbatim: allocation).foregroundStyle(.secondary)
                    }
                    Text("Volume UUID \(volume.uuid.uuidString)").foregroundStyle(.secondary).textSelection(.enabled)
                    if let group = volume.volumeGroup {
                        Text("Group UUID \(group.uuidString)").foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.interfaceFont(.caption)
            }
        } else if count > 0 {
            Text("Volume headers unavailable for this object-map layout.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func apfsRoleName(_ role: RawDiskImageLayout.Container.Volume.Role) -> String? {
        switch role {
        case .unassigned: nil
        case .system: "System"
        case .user: "User"
        case .recovery: "Recovery"
        case .virtualMemory: "Virtual Memory"
        case .preboot: "Preboot"
        case .installer: "Installer"
        case .data: "Data"
        case .baseband: "Baseband"
        case .update: "Update"
        case .xart: "Secure User Data"
        case .hardware: "Hardware"
        case .backup: "Backup"
        case .enterprise: "Enterprise"
        case .prelogin: "Prelogin"
        case .unrecognized(let code): "Role \(String(format: "0x%04X", Int(code)))"
        }
    }

    private func schemeName(_ layout: RawDiskImageLayout) -> String {
        switch layout.scheme {
        case .guid: "GUID Partition Map"
        case .masterBootRecord:
            layout.partitions.contains { $0.id > 4 } ? "Master Boot Record · Logical partitions checked" : "Master Boot Record · Primary partitions"
        case .applePartitionMap: "Apple Partition Map"
        case .volumeOnly: layout.partitions.first?.kind == .apfs ? "APFS container image" : "Volume image"
        case .opticalDisc: "Optical disc image"
        case .unrecognized: "Unrecognized disk layout"
        }
    }

    private func layoutReport(_ layout: RawDiskImageLayout) -> String {
        let format = if guestMetadata != nil {
            "VHDX guest"
        } else {
            switch layout.imageFormat {
            case .raw: "Raw disk image"
            case .udif: "UDIF disk image"
            case .fixedVHD: "Fixed VHD"
            case .qcow2: "QCOW2 disk image"
            }
        }
        var lines = ["Checked Disk Image Layout", format, schemeName(layout), "Capacity: \(layout.byteCount) bytes"]
        if let sector = layout.logicalSectorBytes { lines.append("Logical sector: \(sector) bytes") }
        if let volume = layout.opticalVolume {
            lines.append("ISO 9660: \(volume.capacity) bytes · \(volume.blockBytes) bytes per block")
            if !layout.partitions.isEmpty { lines.append(Self.opticalGapNote) }
        }
        for partition in layout.partitions {
            let kind = name(of: partition.kind)
            let title = layout.scheme == .volumeOnly ? kind : "Partition \(partition.id) · \(kind)"
            let bytes = partition.bytes
            lines.append("\(title): \(bytes.lowerBound) to before \(bytes.upperBound) (\(bytes.upperBound - bytes.lowerBound) bytes)")
            if let name = partition.guidEntry?.name { lines.append("  Partition name: " + StorageScanPresentation.reportName(name)) }
        }
        if let container = layout.extendedMBRContainer {
            let bytes = container.bytes
            lines.append("Extended MBR container in primary slot \(container.primarySlot) · \(bytes.lowerBound) to before \(bytes.upperBound)")
        }
        if let gaps = unallocatedLayoutRanges(layout), !gaps.ranges.isEmpty {
            lines.append(gaps.title)
            lines += gaps.ranges.map { "  \($0.lowerBound) to before \($0.upperBound) (\($0.upperBound - $0.lowerBound) bytes)" }
        }
        if layout.hasUnverifiedEmbeddedMap { lines.append("A separate disk layout could not be verified.") }
        if layout.hasUnverifiedExtendedPartition { lines.append("The extended partition’s logical layout couldn’t be verified.") }
        return lines.joined(separator: "\n")
    }

    private func unallocatedLayoutRanges(_ layout: RawDiskImageLayout) -> (title: String, ranges: [Range<UInt64>])? {
        guard layout.opticalVolume == nil else { return nil }
        if let ranges = layout.guidUnallocatedRanges { return ("Unallocated in GUID usable area", ranges) }
        if let ranges = layout.primaryMBRUnallocatedRanges { return ("Unallocated in primary MBR", ranges) }
        if let ranges = layout.extendedMBROutsideUnallocatedRanges { return ("Unallocated outside MBR primary entries", ranges) }
        return nil
    }

    private func name(of kind: RawDiskImageLayout.PartitionKind) -> String {
        switch kind {
        case .efi: "EFI System"
        case .apfs: "Apple APFS"
        case .macOSExtended: "Mac OS Extended"
        case .basicData: "Microsoft Basic Data"
        case .linuxData: "Linux Data"
        case .ext4: "ext4"
        case .fat32: "FAT32"
        case .fat16: "FAT16"
        case .exFAT: "exFAT"
        case .ntfs: "NTFS"
        case .appleHFS: "Apple HFS family"
        case .partitionMap: "Partition map"
        case .freeSpace: "Free space entry"
        case .other: "Unrecognized type"
        }
    }

    private func allocationMessage(for issue: RawDiskImageLayout.FATBootRecord.AllocationIssue) -> String {
        switch issue {
        case .disagreeingCopies: "The FAT copies disagree, so free space couldn't be verified."
        case .unverifiedEntries: "The FAT entries couldn't be verified for a free-space count."
        case .inspectionLimit: "The FAT exceeds the free-space inspection limit."
        case .unavailable: "The image's FAT couldn't be read for a free-space count."
        }
    }

    private func message(for error: any Error) -> String {
        if let failure = error as? VHDXDiskImage.Failure {
            return switch failure {
            case .invalidMetadata: "The VHDX metadata is incomplete or inconsistent."
            case .unsupportedMetadata: "This VHDX uses unsupported metadata."
            case .pendingLog: "This VHDX has a pending log. Check it with your virtual disk tool."
            case .changed: "The image changed. Refresh the folder and open Properties again."
            }
        }
        return switch error as? RawDiskImageLayout.Failure {
        case .unsupported: "No supported partition map, APFS container, or recognized volume layout was found."
        case .unsupportedImageEncoding: "Use Disk Utility to inspect this disk image format."
        case .invalidLayout: "The image’s layout records are incomplete or inconsistent."
        case .guidCheck(.protectiveMBR): "The GUID partition map’s protective MBR couldn’t be verified."
        case .guidCheck(.primary): "The primary GUID partition table couldn’t be verified."
        case .guidCheck(.backup): "The backup GUID partition table couldn’t be verified."
        case .guidCheck(.conflictingCopies): "The primary and backup GUID partition tables disagree."
        case .changed: "The image changed. Refresh the folder and open Properties again."
        case .unavailable, nil: "Traverse couldn’t read this image’s layout."
        }
    }
}
