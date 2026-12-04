import AppKit
@_spi(ApplicationOwnership) import DiskImages
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor private final class DiskImageAPFSAllocationFields: NSObject {
    typealias Format = BlankDiskImageOptions.PartitionFormat
    typealias Allocation = BlankDiskImageOptions.APFSAllocation

    let view: NSStackView
    private let reserve = NSTextField(string: ""), quota = NSTextField(string: "")
    private let reserveLabel = NSTextField(labelWithString: "Reserve (MiB)")
    private let quotaLabel = NSTextField(labelWithString: "Quota (MiB)")
    weak var sheet: NativeTextInputSheet?
    var onFormatChange: ((NSPopUpButton) -> Void)?

    override init() {
        view = NSStackView(views: [reserveLabel, reserve, quotaLabel, quota])
        super.init()
        view.alignment = .centerY
        view.spacing = InterfaceMetrics.points(8)
        reserve.setAccessibilityLabel("APFS reserve in MiB")
        quota.setAccessibilityLabel("APFS quota in MiB")
        reserve.toolTip = "Set aside this much space for the APFS volume."
        quota.toolTip = "Limit how much space the APFS volume can use."
        for control in [reserveLabel, reserve, quotaLabel, quota] {
            InterfaceMetrics.setFont(control, base: .systemFont(ofSize: NSFont.systemFontSize))
        }
        for field in [reserve, quota] {
            field.placeholderString = "None"
            field.widthAnchor.constraint(equalToConstant: InterfaceMetrics.points(65)).isActive = true
        }
    }

    static func enteringMiB(_ text: String, empty: Int? = nil) -> Int? {
        let value = text.trimmingCharacters(in: .whitespaces)
        if value.isEmpty { return empty }
        guard (1...4).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    var values: Allocation? {
        guard let reserve = Self.enteringMiB(reserve.stringValue, empty: 0),
              let quota = Self.enteringMiB(quota.stringValue, empty: 0) else { return nil }
        return .init(reserveMiB: reserve, quotaMiB: quota)
    }

    func delegate(to delegate: NSTextFieldDelegate) {
        reserve.delegate = delegate
        quota.delegate = delegate
    }

    func describeFirstVolume(_ isFirst: Bool) {
        reserveLabel.stringValue = isFirst ? "First reserve (MiB)" : "Reserve (MiB)"
        quotaLabel.stringValue = isFirst ? "First quota (MiB)" : "Quota (MiB)"
        reserve.setAccessibilityLabel(isFirst ? "First APFS reserve in MiB" : "APFS reserve in MiB")
        quota.setAccessibilityLabel(isFirst ? "First APFS quota in MiB" : "APFS quota in MiB")
    }

    static func applies(to format: Format?) -> Bool { format == .apfs || format == .apfsCaseSensitive }

    func forPartition(format: Format, capacity: UInt64) -> Allocation? {
        guard Self.applies(to: format) else { return .init() }
        guard let values, values.fits(capacityBytes: capacity) else { return nil }
        return values
    }

    @objc func formatChanged(_ sender: NSPopUpButton) {
        view.isHidden = !Self.applies(to: sender.titleOfSelectedItem.flatMap(Format.init(rawValue:)))
        onFormatChange?(sender)
        sheet?.refreshValidation()
    }

    static let issue = "Enter whole MiB within the partition’s capacity. The quota must cover the reserve."

    static func description(_ allocation: Allocation) -> String {
        var facts: [String] = []
        if allocation.reserveMiB > 0 { facts.append("reserve \(allocation.reserveMiB.formatted()) MiB") }
        if allocation.quotaMiB > 0 { facts.append("quota \(allocation.quotaMiB.formatted()) MiB") }
        return facts.isEmpty ? "" : " APFS \(facts.joined(separator: ", "))."
    }
}

@MainActor
enum BlankDiskImageCreation {
    @MainActor private final class Choices: NSObject, NSComboBoxDelegate {
        let view: NSStackView
        private let layouts: [BlankDiskImageOptions.Layout]
        private let fileNames: [String]
        private let layout = NSPopUpButton(), capacity = NSComboBox()
        private let capacityUnit = NSTextField(labelWithString: "MiB")
        private let logicalSector = NSPopUpButton()
        private let sectorRow: NSStackView
        private let volume = NSTextField(string: "UNTITLED")
        private let volumeLabel = NSTextField(labelWithString: "Volume name")
        private let secondVolume = NSTextField(string: "COMPAT")
        private let secondVolumeLabel = NSTextField(labelWithString: "FAT32")
        private let fileVolumeLabel = NSTextField(labelWithString: "Put files on")
        private let fixedFileVolume = NSTextField(labelWithString: "Selected files go on exFAT")
        private let firstVolumeSize = NSTextField(string: "")
        private let firstVolumeSizeLabel = NSTextField(labelWithString: "exFAT size (MiB)")
        private let splitRow: NSStackView
        private let allocation = DiskImageAPFSAllocationFields()
        private let unallocated = NSTextField(string: "")
        private let unallocatedRow: NSStackView
        private let fileVolume = NSPopUpButton()
        private let reviewedCapacity = NSTextField(labelWithString: "")
        var onChange: (() -> Void)?

        init(fileNames: [String]) {
            self.fileNames = fileNames
            layouts = BlankDiskImageOptions.Layout.allCases.filter { fileNames.isEmpty || $0.canIncludeFiles }
            let details = NSStackView(views: [layout, capacity, capacityUnit])
            details.alignment = .centerY
            details.spacing = 10
            details.detachesHiddenViews = true
            let sectorLabel = NSTextField(labelWithString: "Logical sector size")
            sectorRow = NSStackView(views: [sectorLabel, logicalSector])
            sectorRow.alignment = .centerY
            sectorRow.spacing = 8
            let volumeRow = NSStackView(views: [volumeLabel, volume, secondVolumeLabel, secondVolume])
            volumeRow.alignment = .centerY
            volumeRow.spacing = 8
            volumeRow.detachesHiddenViews = true
            let targetControls: [NSView] = fileNames.isEmpty ? [] : [fileVolumeLabel, fileVolume, fixedFileVolume]
            splitRow = NSStackView(views: [firstVolumeSizeLabel, firstVolumeSize] + targetControls)
            splitRow.alignment = .centerY
            splitRow.spacing = 8
            splitRow.detachesHiddenViews = true
            let volumeSizing = NSStackView(views: [splitRow, allocation.view])
            volumeSizing.orientation = .vertical
            volumeSizing.alignment = .leading
            volumeSizing.spacing = InterfaceMetrics.points(6)
            volumeSizing.detachesHiddenViews = true
            // The sheet's accessory height is fixed when it opens. The APFS/exFAT layout shows both rows.
            volumeSizing.heightAnchor.constraint(greaterThanOrEqualToConstant: InterfaceMetrics.points(54)).isActive = true
            let unallocatedLabel = NSTextField(labelWithString: "Leave unallocated (MiB)")
            unallocatedRow = NSStackView(views: [unallocatedLabel, unallocated])
            unallocatedRow.alignment = .centerY
            unallocatedRow.spacing = 8
            view = NSStackView(views: [details, sectorRow, volumeRow, volumeSizing, unallocatedRow, reviewedCapacity])
            super.init()
            view.orientation = .vertical
            view.alignment = .leading
            view.spacing = 8
            // Reserve room for the partition controls when a different layout is chosen.
            view.detachesHiddenViews = false
            layout.addItems(withTitles: layouts.map {
                switch $0 {
                case .guid: "Empty GUID map"
                case .guidFAT32: "FAT32 (GUID)"
                case .fat32: "FAT32 (MBR)"
                case .guidExFAT: "exFAT (GUID)"
                case .mbrExFAT: "exFAT (MBR)"
                case .volumeFAT32: "FAT32 (volume only)"
                case .volumeExFAT: "exFAT (volume only)"
                case .guidFAT16: "FAT16 (GUID)"
                case .fat16: "FAT16 (MBR)"
                case .volumeFAT16: "FAT16 (volume only)"
                case .guidExFATAndFAT32: "exFAT + FAT32 (GUID)"
                case .mbrExFATAndFAT32: "exFAT + FAT32 (MBR)"
                case .guidEFIAndExFAT: "EFI System + exFAT (GUID)"
                case .volumeHFSPlus: "HFS+ (volume only)"
                case .volumeHFSX: "HFS+ Case-sensitive (volume only)"
                case .guidHFSPlus: "HFS+ (GUID)"
                case .guidHFSX: "HFS+ Case-sensitive (GUID)"
                case .mbrHFSPlus: "HFS+ (MBR)"
                case .mbrHFSX: "HFS+ Case-sensitive (MBR)"
                case .appleMapHFSPlus: "HFS+ (Apple Partition Map)"
                case .appleMapHFSX: "Case-sensitive HFS+ (APM)"
                case .volumeExt4: "ext4 (volume only)"
                case .guidExt4: "ext4 (GUID)"
                case .mbrExt4: "ext4 (MBR)"
                case .volumeAPFS: "APFS (volume only)"
                case .volumeAPFSCaseSensitive: "APFS Case-sensitive (volume only)"
                case .guidAPFS: "APFS (GUID)"
                case .guidAPFSCaseSensitive: "APFS Case-sensitive (GUID)"
                case .guidAPFSAndExFAT: "APFS + exFAT (GUID)"
                case .guidAPFSAndFAT32: "APFS + FAT32 (GUID)"
                case .guidAPFSAndAPFS: "APFS + APFS (GUID)"
                case .opticalISO: "ISO 9660 / Joliet"
                }
            })
            if !fileNames.isEmpty, (try? BlankDiskImageOptions.validateIncludedNames(fileNames, in: .fat32)) == nil,
               let firstExFAT = layouts.firstIndex(of: .guidExFAT) {
                layout.selectItem(at: firstExFAT)
            }
            fileVolume.addItems(withTitles: ["FAT32", "exFAT"])
            fileVolume.setAccessibilityLabel("Volume for selected files")
            fixedFileVolume.setAccessibilityIdentifier("disk-image-fixed-file-volume")
            fixedFileVolume.textColor = .secondaryLabelColor
            capacity.addItems(withObjectValues: BlankDiskImageOptions.Size.presets.map { String($0) })
            capacity.stringValue = String(BlankDiskImageOptions.Size.small.rawValue)
            capacity.numberOfVisibleItems = BlankDiskImageOptions.Size.presets.count
            capacity.completes = false
            layout.setAccessibilityLabel("Disk image layout")
            logicalSector.addItems(withTitles: ["512 bytes", "4 KiB"])
            logicalSector.setAccessibilityLabel(sectorLabel.stringValue)
            logicalSector.toolTip = "A raw 4 KiB image needs a reader or virtual disk configured for 4 KiB logical sectors."
            capacity.setAccessibilityLabel("Disk image capacity in MiB")
            volume.setAccessibilityLabel("Volume name")
            secondVolume.setAccessibilityLabel("FAT32 volume name")
            firstVolumeSize.setAccessibilityLabel("exFAT size in MiB")
            unallocated.setAccessibilityLabel("Unallocated space in MiB")
            reviewedCapacity.setAccessibilityIdentifier("disk-image-volume-capacities")
            reviewedCapacity.textColor = .secondaryLabelColor
            reviewedCapacity.font = .systemFont(ofSize: InterfaceMetrics.points(NSFont.smallSystemFontSize))
            reviewedCapacity.heightAnchor.constraint(equalToConstant: InterfaceMetrics.points(20)).isActive = true
            firstVolumeSize.placeholderString = "Automatic"
            unallocated.placeholderString = "0"
            unallocated.toolTip = "Keep this space outside the volumes at the end of the partition map’s usable area."
            let styledControls: [NSControl] = [layout, capacity, capacityUnit, sectorLabel, logicalSector, volumeLabel, volume, secondVolumeLabel, secondVolume,
                fileVolumeLabel, fixedFileVolume,
                firstVolumeSizeLabel, firstVolumeSize, fileVolume, unallocatedLabel, unallocated]
            for control in styledControls {
                InterfaceMetrics.setFont(control, base: .systemFont(ofSize: NSFont.systemFontSize))
            }
            volume.widthAnchor.constraint(equalToConstant: InterfaceMetrics.points(118)).isActive = true
            secondVolume.widthAnchor.constraint(equalToConstant: InterfaceMetrics.points(118)).isActive = true
            capacity.widthAnchor.constraint(equalToConstant: InterfaceMetrics.points(76)).isActive = true
            firstVolumeSize.widthAnchor.constraint(equalToConstant: InterfaceMetrics.points(95)).isActive = true
            unallocated.widthAnchor.constraint(equalToConstant: InterfaceMetrics.points(76)).isActive = true
            layout.target = self
            layout.action = #selector(layoutChanged)
            logicalSector.target = self
            logicalSector.action = #selector(layoutChanged)
            fileVolume.target = self
            fileVolume.action = #selector(layoutChanged)
            capacity.delegate = self
            volume.delegate = self
            secondVolume.delegate = self
            firstVolumeSize.delegate = self
            allocation.delegate(to: self)
            unallocated.delegate = self
            layoutChanged()
        }

        private var selectedLayout: BlankDiskImageOptions.Layout {
            layouts.indices.contains(layout.indexOfSelectedItem) ? layouts[layout.indexOfSelectedItem] : layouts[0]
        }

        private var firstPairedVolumeName: String {
            if selectedLayout.hasEFISystemPartition { return "EFI" }
            if selectedLayout == .guidAPFSAndAPFS { return "First APFS" }
            return selectedLayout.hasAPFS ? "APFS" : "exFAT"
        }

        private var secondPairedVolumeName: String {
            if selectedLayout == .guidAPFSAndAPFS { return "Second APFS" }
            return selectedLayout.secondVolumeFormat?.rawValue ?? "FAT32"
        }

        private var sectorSize: BlankDiskImageOptions.LogicalSectorSize {
            selectedLayout.supportsFourKiBSectors && logicalSector.indexOfSelectedItem == 1 ? .fourKiB : .bytes512
        }

        func validate(filename: String) -> String? {
            if selectedLayout.hasAPFS, !filename.lowercased().hasSuffix(".dmg"),
               !BlankDiskImageOptions.canUseFourKiBSectors(forFilename: filename) {
                reviewedCapacity.stringValue = ""
                return "Use .img or a read-only .dmg for a detached APFS volume."
            }
            if sectorSize == .fourKiB, !BlankDiskImageOptions.canUseFourKiBSectors(forFilename: filename) {
                reviewedCapacity.stringValue = ""
                return "Use a raw .img filename for 4 KiB logical sectors."
            }
            let maximum: Int?
            if selectedLayout.isOptical {
                maximum = BlankDiskImageOptions.isOpticalFilename(filename) ? BlankDiskImageOptions.Size.maximumMiB : nil
            } else {
                maximum = BlankDiskImageOptions.maximumSizeMiB(forFilename: filename)
            }
            guard let maximum else {
                reviewedCapacity.stringValue = ""
                return selectedLayout.isOptical ? "Enter a filename ending in .iso."
                    : "Enter a filename ending in .img, .dmg, or .vhd."
            }
            let issue = issue(maximum: maximum)
            reviewedCapacity.stringValue = issue == nil ? capacityDescription : ""
            reviewedCapacity.toolTip = reviewedCapacity.stringValue
            return issue
        }

        private var capacityDescription: String {
            if selectedLayout.isOptical {
                return fileNames.isEmpty ? "Empty read-only optical image" : "Automatic size · Older ISO readers show short names"
            }
            let geometry = sectorSize == .fourKiB ? "4 KiB logical sectors" : ""
            guard let options, let volumes = options.volumeCapacities else { return geometry }
            func size(_ bytes: UInt64) -> String {
                let quantity = (Double(bytes) / 1_048_576).formatted(.number.precision(.fractionLength(0...2)))
                return quantity + " MiB"
            }
            var capacity = "Volume capacity \(size(volumes.first))"
            if let second = volumes.second {
                capacity = "\(firstPairedVolumeName) \(size(volumes.first)) · \(secondPairedVolumeName) \(size(second))"
            }
            if !geometry.isEmpty { capacity += " · " + geometry }
            let unallocated = options.trailingUnallocatedMiB
            return unallocated == 0 ? capacity : "\(capacity) · \(unallocated.formatted()) MiB unallocated"
        }

        private func issue(maximum: Int) -> String? {
            guard let size, size.rawValue <= maximum else {
                return "Enter \(selectedLayout.minimumSizeMiB(for: sectorSize)) to \(maximum) MiB."
            }
            let maximumUnallocated = BlankDiskImageOptions.maximumTrailingUnallocatedMiB(for: size, layout: selectedLayout,
                logicalSectorSize: sectorSize)
            guard let gap = trailingUnallocatedMiB, gap <= maximumUnallocated else {
                return maximumUnallocated > 0 ? "Enter 0 to \(maximumUnallocated) MiB of unallocated space."
                    : "This capacity has no room for unallocated space."
            }
            let exFAT = selectedLayout.hasExFATLabel
            if selectedLayout.hasVolume && BlankDiskImageOptions.normalizedVolumeLabel(volume.stringValue, for: selectedLayout) == nil {
                if selectedLayout.isOptical { return "Use 1 to 16 letters, digits or underscores for the optical volume name." }
                if selectedLayout.hasHFS { return "Use 1 to 31 letters, digits, spaces, hyphens or underscores for the HFS+ volume name." }
                if selectedLayout.hasExt4 { return "Use 1 to 16 letters, digits, spaces, hyphens or underscores for the ext4 volume name." }
                if selectedLayout.hasGUIDAPFS { return "Use a shorter APFS volume name that fits in the GUID partition map." }
                if selectedLayout.hasAPFS { return "Use a volume name of up to 64 UTF-8 bytes without slash, colon or control characters." }
                return exFAT ? "Use up to 11 characters without reserved punctuation. Some symbols count as two."
                    : "Use 1 to 11 letters, digits, spaces, hyphens or underscores for the volume name."
            }
            if let format = selectedLayout.secondVolumeFormat, format.volumeName(secondVolume.stringValue) == nil {
                if format == .apfs { return "Use a shorter second APFS volume name that fits in the GUID partition map." }
                return format == .exFAT ? "Use up to 11 characters without reserved punctuation for the exFAT name."
                    : "Use 1 to 11 letters, digits, spaces, hyphens or underscores for the FAT32 name."
            }
            if selectedLayout.hasSecondVolume, !firstVolumeSize.stringValue.trimmingCharacters(in: .whitespaces).isEmpty,
               let allowed = BlankDiskImageOptions.pairedFirstVolumeSizeRange(for: size, layout: selectedLayout,
                    trailingUnallocatedMiB: gap, logicalSectorSize: sectorSize),
               enteredMiB(firstVolumeSize.stringValue).map(allowed.contains) != true {
                return "Enter \(allowed.lowerBound) to \(allowed.upperBound) MiB for \(firstPairedVolumeName), or leave its size empty."
            }
            if selectedLayout.hasAPFS {
                guard let options, let capacity = options.volumeCapacities?.first,
                      options.apfsAllocation.fits(capacityBytes: capacity) else {
                    return "Enter whole MiB within the volume capacity. A quota must cover the reserve."
                }
            }
            if !fileNames.isEmpty {
                guard let contentVolume = options?.contentVolume else { return "Choose a volume for the selected files." }
                do { try BlankDiskImageOptions.validateIncludedNames(fileNames, in: contentVolume) }
                catch FileOperationFailure.conflict { return "The selected filenames would collide on this volume." }
                catch {
                    if contentVolume == .opticalISO { return "A selected filename is too long for Joliet or contains unsupported characters." }
                    if selectedLayout.hasHFS { return "Use shorter filenames with standard ASCII characters for this HFS+ image." }
                    if contentVolume == .ext4 { return "Use filenames up to 255 UTF-8 bytes without control characters." }
                    return contentVolume == .exFAT ? "Rename the selected files that use unsupported names."
                        : "A selected filename needs exFAT or a different name."
                }
            }
            return nil
        }

        private func enteredMiB(_ input: String) -> Int? {
            DiskImageAPFSAllocationFields.enteringMiB(input)
        }

        private var size: BlankDiskImageOptions.Size? {
            if selectedLayout.isOptical { return .small }
            guard let amount = enteredMiB(capacity.stringValue), amount >= selectedLayout.minimumSizeMiB(for: sectorSize) else { return nil }
            return .init(rawValue: amount)
        }

        private var trailingUnallocatedMiB: Int? {
            guard selectedLayout.canLeaveUnallocatedSpace else { return 0 }
            return optionalMiB(unallocated.stringValue)
        }

        private func optionalMiB(_ input: String) -> Int? {
            input.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : enteredMiB(input)
        }

        var options: BlankDiskImageOptions? {
            guard let size, let trailingUnallocatedMiB else { return nil }
            let allocation = selectedLayout.hasAPFS ? self.allocation.values : .init()
            guard let allocation else { return nil }
            let split = selectedLayout.hasSecondVolume && !selectedLayout.hasEFISystemPartition
            let content: BlankDiskImageOptions.IncludedFilesVolume? = if !fileNames.isEmpty && split {
                if selectedLayout.hasAPFS { selectedLayout.secondVolumeFormat == .exFAT ? .exFAT : .fat32 }
                else { fileVolume.indexOfSelectedItem == 1 ? .exFAT : .fat32 }
            } else { nil }
            return .init(layout: selectedLayout, size: size, volumeLabel: volume.stringValue, secondVolumeLabel: secondVolume.stringValue,
                firstVolumeSizeMiB: split ? enteredMiB(firstVolumeSize.stringValue) : nil,
                includedFilesVolume: content,
                trailingUnallocatedMiB: trailingUnallocatedMiB, logicalSectorSize: sectorSize, apfsAllocation: allocation)
        }

        @objc private func layoutChanged() {
            volume.isEnabled = selectedLayout.hasVolume
            let paired = selectedLayout.hasSecondVolume
            let efi = selectedLayout.hasEFISystemPartition
            let pairedAPFS = paired && selectedLayout.hasAPFS
            let dualAPFS = selectedLayout == .guidAPFSAndAPFS
            capacity.isHidden = selectedLayout.isOptical
            capacityUnit.isHidden = selectedLayout.isOptical
            let minimum = selectedLayout.minimumSizeMiB(for: sectorSize)
            if efi || pairedAPFS, let amount = enteredMiB(capacity.stringValue), amount < minimum {
                capacity.stringValue = String(minimum)
            }
            volumeLabel.stringValue = paired ? firstPairedVolumeName : "Volume name"
            volume.setAccessibilityLabel(paired ? "\(firstPairedVolumeName) volume name" : "Volume name")
            secondVolumeLabel.stringValue = secondPairedVolumeName
            secondVolume.setAccessibilityLabel("\(secondVolumeLabel.stringValue) volume name")
            firstVolumeSizeLabel.stringValue = "\(firstPairedVolumeName) size (MiB)"
            firstVolumeSize.setAccessibilityLabel("\(firstPairedVolumeName) size in MiB")
            firstVolumeSize.toolTip = "Leave empty to split the space evenly. An amount sets the \(firstPairedVolumeName) capacity."
            layout.toolTip = if efi { "Creates an EFI System Partition with an empty EFI directory. Selected files go on exFAT." }
                else if dualAPFS { "Creates two independent empty APFS containers with their own partitions." }
                else if pairedAPFS { "Creates one APFS volume and a separate \(secondPairedVolumeName) volume. Selected files go on \(secondPairedVolumeName)." }
                else if selectedLayout.hasHFS { "Creates a detached HFS+ volume without a journal." }
                else if selectedLayout.hasExt4 { "Creates a detached ext4 volume for Linux. Selected files have root ownership and owner-only data access." }
                else if selectedLayout.isOptical { "Creates a read-only optical image with Joliet filenames." }
                else { nil }
            secondVolume.isHidden = !paired
            secondVolumeLabel.isHidden = !paired
            let choosesFileVolume = !fileNames.isEmpty && !pairedAPFS && selectedLayout.secondVolumeFormat == .fat32
            fileVolumeLabel.isHidden = !choosesFileVolume
            fileVolume.isHidden = !choosesFileVolume
            fixedFileVolume.isHidden = fileNames.isEmpty || !pairedAPFS
            if !fixedFileVolume.isHidden { fixedFileVolume.stringValue = "Selected files go on \(secondPairedVolumeName)" }
            splitRow.isHidden = !paired || efi
            allocation.view.isHidden = !selectedLayout.hasAPFS
            allocation.describeFirstVolume(dualAPFS)
            unallocatedRow.isHidden = !selectedLayout.canLeaveUnallocatedSpace
            sectorRow.isHidden = !selectedLayout.supportsFourKiBSectors
            onChange?()
        }

        func controlTextDidChange(_ notification: Notification) { onChange?() }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
        }
    }

    static var available: Bool {
        !GeneratedArchiveDriveReview.requested && !GeneratedDriveImageReview.requested && !GeneratedSandboxReview.admitted
            && (AppFeatureAvailability.policy.edition == .development || AppFeatureAvailability.hasReleasePreviewProfile)
    }

    static func choose(in window: NSWindow, fileNames: [String]) async -> (name: String, options: BlankDiskImageOptions)? {
        let includesFiles = !fileNames.isEmpty
        let choices = Choices(fileNames: fileNames)
        let message = if includesFiles {
            "Include the data of \(fileNames.count) selected files at the root of the new volume. "
                + "The copies omit macOS permissions, attributes and dates. The original files stay in place. "
                + "Use .iso for ISO 9660, .img for raw, .dmg for read-only DMG, or .vhd for fixed VHD."
        } else {
            "Create a detached image in the current folder. Use .iso for ISO 9660, .img for raw, .dmg for read-only DMG, or .vhd for fixed VHD."
        }
        let sheet = NativeTextInputSheet(title: includesFiles ? "Disk Image with Selected Files" : "New Disk Image",
            confirmTitle: "Create Image", message: message,
            initial: "Untitled.img", fieldLabel: "Image filename", additionalControl: choices.view) { name in
                choices.validate(filename: name)
            }
        choices.onChange = { [weak sheet] in sheet?.refreshValidation() }
        guard let name = await sheet.choose(in: window), let options = choices.options else { return nil }
        return (name, options)
    }
}

@MainActor private final class DiskImagePartitionFormats: NSObject {
    let popup = NSPopUpButton(frame: .zero)
    let allocation = DiskImageAPFSAllocationFields()
    private let partitions: NSPopUpButton
    private let offer: RawDiskImageLayout.EditablePartitions
    weak var sheet: NativeTextInputSheet? { didSet { formatChanged() } }

    init(_ partitions: NSPopUpButton, offer: RawDiskImageLayout.EditablePartitions) {
        self.partitions = partitions
        self.offer = offer
        super.init()
        popup.setAccessibilityLabel("New volume format")
        popup.target = self
        popup.action = #selector(formatChanged)
        partitions.target = self
        partitions.action = #selector(partitionChanged)
        partitionChanged()
    }

    private var selectedPartition: RawDiskImageLayout.Partition? {
        let index = partitions.indexOfSelectedItem
        return offer.partitions.indices.contains(index) ? offer.partitions[index] : nil
    }

    var selection: (partition: RawDiskImageLayout.Partition, format: BlankDiskImageOptions.PartitionFormat)? {
        guard let partition = selectedPartition, let title = popup.titleOfSelectedItem,
              let format = BlankDiskImageOptions.PartitionFormat(rawValue: title), offer.formats(for: partition.id).contains(format)
        else { return nil }
        return (partition, format)
    }

    @objc private func partitionChanged() {
        let previous = popup.titleOfSelectedItem
        let choices = selectedPartition.map { offer.formats(for: $0.id) } ?? []
        popup.removeAllItems()
        popup.addItems(withTitles: choices.map(\.rawValue))
        if let previous, popup.item(withTitle: previous) != nil { popup.selectItem(withTitle: previous) }
        popup.isEnabled = !choices.isEmpty
        formatChanged()
    }

    @objc private func formatChanged() {
        guard let sheet else { return }
        allocation.view.isHidden = !DiskImageAPFSAllocationFields.applies(to: selection?.format)
        sheet.refreshValidation()
    }
}

@MainActor
extension BrowserViewController {
    var canCreateBlankDiskImage: Bool {
        guard BlankDiskImageCreation.available, canModifyCurrentFolder, recoverableFileOperations != nil,
              let folder = location.directoryURL else { return false }
        return !ordinaryOperationRequiresFinder([folder])
    }

    @objc func createBlankDiskImage(_ sender: Any?) {
        reviewNewDiskImage(including: [])
    }

    var canCreateDiskImageWithSelectedFiles: Bool { diskImageInputRows != nil }

    private var diskImageInputRows: [FileEntry]? {
        guard canCreateBlankDiskImage, let directory = location.directoryURL,
              (1...BlankDiskImageOptions.maximumIncludedFiles).contains(selectedItemCount) else { return nil }
        let urls = orderedSelectedURLs(upTo: BlankDiskImageOptions.maximumIncludedFiles)
        guard urls.count == selectedItemCount, !ordinaryOperationRequiresFinder(urls) else { return nil }
        var remaining = Int64(BlankDiskImageOptions.maximumIncludedFileBytes)
        var rows: [FileEntry] = []
        for url in urls {
            guard url.deletingLastPathComponent() == directory, let index = rowsByURL[url],
                  displayedEntries.indices.contains(index) else { return nil }
            let row = displayedEntries[index]
            guard row.url == url, row.kind == .file, !row.isDataless, row.hasListedFileIdentity,
                  let bytes = row.byteCount, (0...remaining).contains(bytes) else { return nil }
            remaining -= bytes
            rows.append(row)
        }
        return rows
    }

    @objc func createDiskImageWithSelectedFiles(_ sender: Any?) {
        guard let rows = diskImageInputRows else { return }
        reviewNewDiskImage(including: rows)
    }

    private enum DerivedDiskImage {
        case partitionCopy, guidRecovery, guidGrowth, guidShrink, fatGrowth, fatShrink, guidSectorConversion, mbrConversion, guidToMBR, fixedVHDConversion, readOnlyDMGConversion, volumeWrapping
        case exFATShrink, exFATGrowth, exFATPartitionGrowth, exFATPartitionShrink, ext4Resize, vhdxRawCopy, vhdxFixedCopy, qcow2Conversion
        case fatPartitionGrowth, fatPartitionShrink, ext4PartitionGrowth, ext4PartitionShrink
        case partitionAddition, partitionNaming, partitionMoving, partitionFormatting, partitionRemoval, volumeFormatting
        case fatMirrorRepair, fat32BootRepair, fat32InformationRepair, exFATBootRepair, volumeLabelEdit, apfsHeaderRepair, hfsHeaderRepair
        case ext4SuperblockRepair

        var title: String {
            switch self {
            case .partitionCopy: "Copy Partition"
            case .guidRecovery: "Rebuild GUID Partition Table"
            case .guidGrowth: "Grow Disk Image"
            case .guidShrink: "Shrink Disk Image"
            case .fatGrowth: "Grow FAT Volume"
            case .fatShrink: "Shrink FAT Volume"
            case .exFATShrink: "Shrink exFAT Volume"
            case .exFATGrowth: "Grow exFAT Volume"
            case .ext4Resize: "Resize ext4 Volume in New Image"
            case .exFATPartitionGrowth: "Grow exFAT Partition"
            case .exFATPartitionShrink: "Shrink exFAT Partition"
            case .fatPartitionGrowth: "Grow FAT Partition"
            case .fatPartitionShrink: "Shrink FAT Partition"
            case .ext4PartitionGrowth: "Grow ext4 Partition"
            case .ext4PartitionShrink: "Shrink ext4 Partition"
            case .guidSectorConversion: "Change GUID Sector Size in New Image"
            case .mbrConversion: "Convert Partition Map to GUID"
            case .guidToMBR: "Convert GUID Image to MBR"
            case .fixedVHDConversion: "Convert Disk Image"
            case .vhdxRawCopy: "Convert VHDX to Raw Image"
            case .vhdxFixedCopy: "Convert Raw Image to Fixed VHDX"
            case .qcow2Conversion: "Convert Raw Image or QCOW2"
            case .readOnlyDMGConversion: "Convert Raw Image or Read-Only DMG"
            case .volumeWrapping: "Wrap Volume in GUID Image"
            case .partitionAddition: "Add Partition"
            case .partitionNaming: "Rename Partition in New Image"
            case .partitionMoving: "Move Partition in New Image"
            case .partitionFormatting: "Format Partition in New Image"
            case .partitionRemoval: "Remove Partition in New Image"
            case .volumeFormatting: "Format Volume in New Image"
            case .fatMirrorRepair: "Rebuild FAT Allocation Table in New Image"
            case .fat32BootRepair: "Rebuild FAT32 Boot Sector in New Image"
            case .fat32InformationRepair: "Rebuild FAT32 Free-Space Information in New Image"
            case .exFATBootRepair: "Rebuild exFAT Boot Region in New Image"
            case .volumeLabelEdit: "Rename Volume in New Image"
            case .apfsHeaderRepair: "Rebuild APFS Container Header in New Image"
            case .hfsHeaderRepair: "Rebuild HFS Volume Header in New Image"
            case .ext4SuperblockRepair: "Rebuild ext4 Superblock in New Image"
            }
        }

        var progress: String {
            switch self {
            case .partitionCopy: "Copying the checked partition…"
            case .guidRecovery: "Rebuilding the GUID partition table…"
            case .guidGrowth: "Creating the larger disk image…"
            case .guidShrink: "Creating the smaller disk image…"
            case .fatGrowth: "Checking and saving the larger FAT volume…"
            case .fatShrink: "Checking and saving the smaller FAT volume…"
            case .exFATShrink: "Checking and saving the smaller exFAT volume…"
            case .exFATGrowth: "Checking and saving the larger exFAT volume…"
            case .ext4Resize: "Checking allocation and saving the resized ext4 volume…"
            case .exFATPartitionGrowth, .exFATPartitionShrink, .fatPartitionGrowth, .fatPartitionShrink,
                    .ext4PartitionGrowth, .ext4PartitionShrink:
                "Checking free space and saving the resized partition image…"
            case .guidSectorConversion: "Creating the image with a new sector size…"
            case .mbrConversion: "Creating the GUID image…"
            case .guidToMBR: "Creating the MBR image…"
            case .fixedVHDConversion: "Creating the converted disk image…"
            case .vhdxRawCopy: "Checking and copying the VHDX disk data…"
            case .vhdxFixedCopy: "Checking and saving the fixed VHDX…"
            case .qcow2Conversion: "Checking and copying the disk image…"
            case .readOnlyDMGConversion: "Checking the disk data and creating the copy…"
            case .volumeWrapping: "Copying the volume into a GUID image…"
            case .partitionAddition: "Creating the partitioned image…"
            case .partitionNaming: "Creating the image with the new partition name…"
            case .partitionMoving: "Copying the partition to its new position…"
            case .partitionFormatting, .volumeFormatting: "Creating the reformatted image…"
            case .partitionRemoval: "Creating the image with unallocated space…"
            case .fatMirrorRepair: "Rebuilding the erased FAT allocation table…"
            case .fat32BootRepair: "Rebuilding the FAT32 boot sector…"
            case .fat32InformationRepair: "Rebuilding FAT32 free-space information…"
            case .exFATBootRepair: "Rebuilding the exFAT boot region…"
            case .volumeLabelEdit: "Creating the renamed volume image…"
            case .apfsHeaderRepair: "Rebuilding the erased APFS container header…"
            case .hfsHeaderRepair: "Rebuilding the erased HFS volume header…"
            case .ext4SuperblockRepair: "Rebuilding the erased ext4 superblock…"
            }
        }

        func supports(_ row: FileEntry) -> Bool {
            switch self {
            case .partitionCopy: RawDiskImageLayout.supportsPartitionCopy(row)
            case .guidRecovery: RawDiskImageLayout.supportsGUIDRecovery(row)
            case .guidGrowth: RawDiskImageLayout.supportsCapacityResize(row, shrinking: false)
            case .guidShrink: RawDiskImageLayout.supportsCapacityResize(row, shrinking: true)
            case .fatGrowth, .fatShrink: RawDiskImageLayout.supportsFATVolumeResize(row)
            case .exFATShrink, .exFATGrowth: RawDiskImageLayout.supportsExFATVolumeResize(row,
                direction: self == .exFATGrowth ? .grow : .shrink)
            case .ext4Resize: RawDiskImageLayout.supportsExt4VolumeResize(row)
            case .exFATPartitionGrowth:
                RawDiskImageLayout.supportsPartitionResize(row, format: .exFAT, direction: .grow)
            case .exFATPartitionShrink:
                RawDiskImageLayout.supportsPartitionResize(row, format: .exFAT, direction: .shrink)
            case .fatPartitionGrowth, .fatPartitionShrink:
                RawDiskImageLayout.supportsPartitionResize(row, format: .fat16, direction: self == .fatPartitionGrowth ? .grow : .shrink)
            case .ext4PartitionGrowth, .ext4PartitionShrink:
                RawDiskImageLayout.supportsPartitionResize(row, format: .ext4, direction: self == .ext4PartitionGrowth ? .grow : .shrink)
            case .guidSectorConversion: RawDiskImageLayout.supportsGUIDSectorConversion(row)
            case .mbrConversion: RawDiskImageLayout.supportsPrimaryMBRConversion(row)
            case .guidToMBR: RawDiskImageLayout.supportsGUIDToPrimaryMBR(row)
            case .fixedVHDConversion: RawDiskImageLayout.supportsFixedVHDConversion(row)
            case .vhdxRawCopy: VHDXDiskImage.supportsRawCopy(row)
            case .vhdxFixedCopy: VHDXDiskImage.supportsFixedCopy(row)
            case .qcow2Conversion: QCOW2Conversion.supports(row)
            case .readOnlyDMGConversion: RawDiskImageLayout.supportsReadOnlyDMGConversion(row)
            case .volumeWrapping: RawDiskImageLayout.supportsVolumeGUIDCopy(row)
            case .partitionNaming: RawDiskImageLayout.canInspectPartitionNames(row)
            case .partitionAddition: RawDiskImageLayout.canInspectPartitionAddition(row)
            case .partitionFormatting, .partitionRemoval: RawDiskImageLayout.canInspectEditablePartitions(row)
            case .partitionMoving: RawDiskImageLayout.canInspectPartitionMove(row)
            case .fatMirrorRepair: RawDiskImageLayout.supportsFATMirrorRepair(row)
            case .fat32BootRepair, .fat32InformationRepair: RawDiskImageLayout.supportsFAT32BootRepair(row)
            case .exFATBootRepair: RawDiskImageLayout.supportsExFATBootRepair(row)
            case .volumeLabelEdit: RawDiskImageLayout.supportsVolumeLabelEdit(row)
            case .apfsHeaderRepair: RawDiskImageLayout.supportsAPFSHeaderRepair(row)
            case .hfsHeaderRepair: RawDiskImageLayout.supportsHFSHeaderRepair(row)
            case .ext4SuperblockRepair: RawDiskImageLayout.supportsExt4SuperblockRepair(row)
            case .volumeFormatting: RawDiskImageLayout.supportsStandaloneVolumeFormatting(row)
            }
        }
    }

    var canCopyPartitionToImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .partitionCopy) != nil }
    var canRebuildGUIDTableInNewImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .guidRecovery) != nil }
    var canGrowGUIDImageToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .guidGrowth) != nil }
    var canShrinkGUIDImageToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .guidShrink) != nil }
    var canShrinkFATVolumeToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fatShrink) != nil }
    var canShrinkExFATVolumeToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .exFATShrink) != nil }
    var canGrowExFATVolumeToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .exFATGrowth) != nil }
    var canResizeExt4VolumeToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .ext4Resize) != nil }
    var canGrowExt4PartitionToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .ext4PartitionGrowth) != nil }
    var canShrinkExt4PartitionToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .ext4PartitionShrink) != nil }
    var canGrowExFATPartitionToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .exFATPartitionGrowth) != nil }
    var canShrinkExFATPartitionToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .exFATPartitionShrink) != nil }
    var canGrowFATPartitionToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fatPartitionGrowth) != nil }
    var canShrinkFATPartitionToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fatPartitionShrink) != nil }
    var canGrowFATVolumeToNewFile: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fatGrowth) != nil }
    var canChangeGUIDImageSectorSize: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .guidSectorConversion) != nil }
    var canConvertMBRImageToGUID: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .mbrConversion) != nil }
    var canConvertGUIDImageToMBR: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .guidToMBR) != nil }
    var canConvertFixedVHDImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fixedVHDConversion) != nil }
    var canConvertVHDXToRawImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .vhdxRawCopy) != nil }
    var canConvertRawImageToVHDX: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .vhdxFixedCopy) != nil }
    var canConvertQCOW2Image: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .qcow2Conversion) != nil }
    var canConvertReadOnlyDMG: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .readOnlyDMGConversion) != nil }
    var canWrapVolumeInGUIDImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .volumeWrapping) != nil }
    var canRenamePartitionInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .partitionNaming) != nil }
    var canMovePartitionInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .partitionMoving) != nil }
    var canAddPartitionToImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .partitionAddition) != nil }
    var canFormatPartitionInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .partitionFormatting) != nil }
    var canFormatVolumeInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .volumeFormatting) != nil }
    var canRemovePartitionInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .partitionRemoval) != nil }
    var canRebuildFATMirrorInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fatMirrorRepair) != nil }
    var canRebuildFAT32BootInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fat32BootRepair) != nil }
    var canRebuildFAT32InformationInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .fat32InformationRepair) != nil }
    var canRebuildExFATBootInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .exFATBootRepair) != nil }
    var canRenameVolumeInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .volumeLabelEdit) != nil }
    var canRebuildAPFSHeaderInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .apfsHeaderRepair) != nil }
    var canRebuildHFSHeaderInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .hfsHeaderRepair) != nil }
    var canRebuildExt4SuperblockInImage: Bool { canCreateBlankDiskImage && selectedDiskImage(for: .ext4SuperblockRepair) != nil }

    // The command owns the preparation slot during review and the operation slot
    // afterward. Recheck the row without requiring those slots to be idle.
    private func selectedDiskImage(for action: DerivedDiskImage) -> FileEntry? {
        guard !metadataSearch.isShowingResults, selectedItemCount == 1, let directory = location.directoryURL,
              let source = orderedSelectedURLs.first, source.deletingLastPathComponent() == directory,
              !ordinaryOperationRequiresFinder([directory, source]),
              let index = rowsByURL[source], displayedEntries.indices.contains(index) else { return nil }
        let row = displayedEntries[index]
        return row.url == source && action.supports(row) ? row : nil
    }

    @objc func copyPartitionToImage(_ sender: Any?) { reviewDerivedDiskImage(.partitionCopy) }
    @objc func rebuildGUIDTableInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.guidRecovery) }
    @objc func growGUIDImageToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.guidGrowth) }
    @objc func shrinkGUIDImageToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.guidShrink) }
    @objc func shrinkFATVolumeToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.fatShrink) }
    @objc func shrinkExFATVolumeToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.exFATShrink) }
    @objc func growExFATVolumeToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.exFATGrowth) }
    @objc func resizeExt4VolumeToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.ext4Resize) }
    @objc func growExt4PartitionToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.ext4PartitionGrowth) }
    @objc func shrinkExt4PartitionToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.ext4PartitionShrink) }
    @objc func growExFATPartitionToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.exFATPartitionGrowth) }
    @objc func shrinkExFATPartitionToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.exFATPartitionShrink) }
    @objc func growFATPartitionToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.fatPartitionGrowth) }
    @objc func shrinkFATPartitionToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.fatPartitionShrink) }
    @objc func growFATVolumeToNewFile(_ sender: Any?) { reviewDerivedDiskImage(.fatGrowth) }
    @objc func changeGUIDImageSectorSize(_ sender: Any?) { reviewDerivedDiskImage(.guidSectorConversion) }
    @objc func convertMBRImageToGUID(_ sender: Any?) { reviewDerivedDiskImage(.mbrConversion) }
    @objc func convertGUIDImageToMBR(_ sender: Any?) { reviewDerivedDiskImage(.guidToMBR) }
    @objc func convertFixedVHDImage(_ sender: Any?) { reviewDerivedDiskImage(.fixedVHDConversion) }
    @objc func convertVHDXToRawImage(_ sender: Any?) { reviewDerivedDiskImage(.vhdxRawCopy) }
    @objc func convertQCOW2Image(_ sender: Any?) { reviewDerivedDiskImage(.qcow2Conversion) }
    @objc func convertRawImageToVHDX(_ sender: Any?) { reviewDerivedDiskImage(.vhdxFixedCopy) }
    @objc func convertReadOnlyDMG(_ sender: Any?) { reviewDerivedDiskImage(.readOnlyDMGConversion) }
    @objc func wrapVolumeInGUIDImage(_ sender: Any?) { reviewDerivedDiskImage(.volumeWrapping) }
    @objc func renamePartitionInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.partitionNaming) }
    @objc func movePartitionInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.partitionMoving) }
    @objc func addPartitionToImage(_ sender: Any?) { reviewDerivedDiskImage(.partitionAddition) }
    @objc func formatPartitionInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.partitionFormatting) }
    @objc func formatVolumeInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.volumeFormatting) }
    @objc func removePartitionInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.partitionRemoval) }
    @objc func rebuildFATMirrorInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.fatMirrorRepair) }
    @objc func rebuildFAT32BootInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.fat32BootRepair) }
    @objc func rebuildFAT32InformationInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.fat32InformationRepair) }
    @objc func rebuildExFATBootInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.exFATBootRepair) }
    @objc func renameVolumeInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.volumeLabelEdit) }
    @objc func rebuildAPFSHeaderInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.apfsHeaderRepair) }
    @objc func rebuildHFSHeaderInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.hfsHeaderRepair) }
    @objc func rebuildExt4SuperblockInNewImage(_ sender: Any?) { reviewDerivedDiskImage(.ext4SuperblockRepair) }

    private func reviewDerivedDiskImage(_ action: DerivedDiskImage) {
        guard canCreateBlankDiskImage, let row = selectedDiskImage(for: action), let folder = location.directoryURL,
              let engine = recoverableFileOperations,
              let window = viewIfLoaded?.window, isControlledVerification || window.isKeyWindow else { return }
        let tab = activeID, visit = sessionID, initialRoots = chosenCloudRoots
        prepareOperation(observing: [folder, row.url], preventingMaterialization: true) { [weak window] browser, selection, access in
            guard let window else { return }
            @MainActor func ownsVisit() -> Bool {
                !browser.isBrowserSuspended && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                    && browser.activeID == tab && browser.sessionID == visit && browser.location.directoryURL == folder
                    && browser.isActiveCommandPane && browser.recoverableFileOperations === engine
            }
            @MainActor func maySubmit() -> Bool {
                !Task.isCancelled && ownsVisit() && window.attachedSheet == nil
                    && (browser.isControlledVerification || window.isKeyWindow) && browser.selectedDiskImage(for: action) == row
            }
            guard maySubmit() else { return }
            let suggestedName: String
            let message: String
            let prepare: @MainActor (String, [URL]) async throws -> ReceivedFilePlan
            do {
                switch action {
                case .partitionCopy:
                    let copy = try await RawDiskImageLayout.inspectPartitionCopy(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let partitions = copy.partitions
                    guard let first = partitions.first else { throw FileOperationFailure.unsupported }
                    let id: Int?
                    func format(_ part: RawDiskImageLayout.Partition) -> String {
                        if part.fat16BootRecord != nil { return "FAT16" }
                        if part.fat32BootRecord != nil { return "FAT32" }
                        if part.exFATBootRecord != nil { return "exFAT" }
                        if part.ntfsBootRecord != nil { return "NTFS" }
                        if let hfs = part.hfsVolumeHeader { return hfs.format == .hfsX ? "HFSX" : "HFS+" }
                        return part.ext4Superblock == nil ? "APFS" : "ext4"
                    }
                    if partitions.count == 1 { id = first.id }
                    else {
                        let choices = partitions.map { part in
                            let volumeName = part.exFATBootRecord?.rootMetadata?.volumeLabel ?? part.fat32BootRecord?.volumeLabel
                                ?? part.fat16BootRecord?.volumeLabel ?? part.ntfsBootRecord?.volumeMetadata?.label
                                ?? part.ext4Superblock?.volumeLabel
                            let name = (part.guidEntry?.name ?? volumeName).map { " · \($0)" } ?? ""
                            return NativeChoiceSheet<Int>.Row(title: "\(format(part)) Partition \(part.id)\(name)",
                                detail: FileSizeText.unsigned(part.bytes.upperBound - part.bytes.lowerBound), value: part.id)
                        }
                        id = await NativeChoiceSheet(title: action.title, heading: "Choose a Partition",
                            confirm: "Continue", rows: choices).choose(in: window)
                    }
                    guard let id, let partition = partitions.first(where: { $0.id == id }), maySubmit() else { return }
                    let label = format(partition)
                    suggestedName = "\(label) Partition \(id).img"
                    if partition.fat16BootRecord != nil || partition.fat32BootRecord != nil || partition.exFATBootRecord != nil
                        || partition.ntfsBootRecord != nil {
                        message = "Save the checked \(label) volume as a separate .img file. Traverse updates its boot offsets for the standalone image. Your original image stays in place."
                    } else {
                        message = "Copy all bytes of the checked \(label) partition into a separate .img file in this folder."
                    }
                    prepare = { name, roots in
                        try await copy.prepare(id, of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .guidRecovery:
                    let recovery = try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Rebuilt Image.img"
                    let partitions = recovery.partitionCount == 1 ? "1 partition" : "\(recovery.partitionCount) partitions"
                    switch recovery.kind {
                    case .backupLocation:
                        message = "Move the checked backup GUID table for \(partitions) to the end of this extended image. Both original tables agree and the added space is empty. The separate copy keeps the same partitions."
                    case .protectiveMBR:
                        message = "Rebuild the erased protective MBR in a separate .img. Both GUID tables agree on \(partitions) and all other bytes stay intact."
                    case .headerChecksum(let side):
                        let label = side == .primary ? "primary" : "backup"
                        message = "Repair the \(label) GUID header checksum in a separate .img. Both copies agree on \(partitions), and all other bytes stay intact."
                    case .table(let side):
                        let label = side == .primary ? "primary" : "backup"
                        message = "Build a separate .img with the recovered \(label) GUID table for \(partitions). The copy carries the source disk and partition identifiers."
                    }
                    prepare = { name, roots in
                        try await recovery.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .fatMirrorRepair:
                    let recovery = try await RawDiskImageLayout.inspectFATMirrorRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Rebuilt FAT Image.img"
                    let format = recovery.isFAT32 ? "FAT32" : "FAT16"
                    message = "Recover erased \(format) table \(recovery.erasedTableNumber) in partition \(recovery.partitionID) "
                        + "from the surviving allocation table. The separate image keeps the original partition layout and file data."
                    prepare = { name, roots in
                        try await recovery.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .fat32BootRepair:
                    let repair = try await RawDiskImageLayout.inspectFAT32BootRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Rebuilt FAT32 Image.img"
                    let volume = repair.volumeLabel.map { "“\($0)”" } ?? "the FAT32 volume"
                    let location = repair.partitionID.map { " in partition \($0)" } ?? ""
                    let side = repair.side == .main ? "main" : "backup"
                    message = "Recover the erased \(side) boot sector of \(volume)\(location) from its checked counterpart. "
                        + "The new image keeps the allocation, file data and all other bytes."
                    prepare = { name, roots in
                        try await repair.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .fat32InformationRepair:
                    let repair = try await RawDiskImageLayout.inspectFAT32InformationRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Rebuilt FAT32 Free Space.img"
                    let sectors = repair.repairsMain && repair.repairsBackup ? "both erased FSInfo sectors"
                        : repair.repairsMain ? "the erased main FSInfo sector" : "the erased backup FSInfo sector"
                    let volume = repair.volumeLabel.map { "“\($0)”" } ?? "the FAT32 volume"
                    let location = repair.partitionID.map { " in partition \($0)" } ?? ""
                    message = "Rebuild \(sectors) of \(volume)\(location) in a separate image. "
                        + "Both allocation tables agree on \(repair.freeClusters.formatted()) free clusters. All other bytes stay intact."
                    prepare = { name, roots in
                        try await repair.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .exFATBootRepair:
                    let repair = try await RawDiskImageLayout.inspectExFATBootRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Rebuilt exFAT Image.img"
                    let volume = repair.volumeLabel.map { "“\($0)”" } ?? "the exFAT volume"
                    let partition = repair.partitionID.map { " in partition \($0)" } ?? ""
                    let location = partition + (repair.logicalSectorBytes == 4_096 ? " (4 KiB logical sectors)" : "")
                    message = if repair.region == .main {
                        "Recover the erased main boot region of \(volume)\(location) from its checked backup. "
                            + "The recovered volume is marked as needing a filesystem check. All other bytes stay intact."
                    } else {
                        "Copy the checked main boot region of \(volume)\(location) into its erased backup. "
                            + "All other bytes stay intact."
                    }
                    prepare = { name, roots in
                        try await repair.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .volumeLabelEdit:
                    var verificationDirectory: URL?
                    if let directory = browser.developmentStateDirectory {
                        do {
                            try await AppStoragePreparation.owner(for: directory).prepare()
                            verificationDirectory = directory
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // Other filesystems and a standalone APFS container can be checked without this scratch space.
                        }
                    }
                    guard maySubmit() else { return }
                    let offer = try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: initialRoots, retaining: access,
                        apfsVerificationDirectory: verificationDirectory)
                    guard maySubmit(), let first = offer.partitions.first else { return }
                    let selected: Int?
                    if offer.partitions.count == 1 { selected = first.id }
                    else {
                        let rows = offer.partitions.map { part in
                            let label = offer.currentName(for: part) ?? "Untitled"
                            let format = offer.formatName(for: part) ?? "Volume"
                            return NativeChoiceSheet<Int>.Row(title: label, detail: "Partition \(part.id) · \(format)", value: part.id)
                        }
                        selected = await NativeChoiceSheet(title: action.title, heading: "Choose a Volume",
                            confirm: "Continue", rows: rows).choose(in: window, allowingControlledVerification: browser.isControlledVerification)
                    }
                    guard let selected, let target = offer.partitions.first(where: { $0.id == selected }),
                          let formatName = offer.formatName(for: target), maySubmit() else { return }
                    let format = offer.format(for: target)
                    let currentName = offer.currentName(for: target) ?? ""
                    let rename = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "Enter a new volume name for the separate image.",
                        initial: currentName, fieldLabel: "Volume name") {
                        guard offer.volumeName($0, for: selected) == nil else { return nil }
                        return offer.volumeNameValidationMessage(for: target)
                    }
                    guard let entered = await rename.choose(in: window), maySubmit(),
                          let label = offer.volumeName(entered, for: selected) else { return }
                    let volumeFormat = format == .fat16 || format == .fat32 ? "FAT" : formatName
                    let fileExtension = offer.isFixedVHD ? "vhd" : "img"
                    suggestedName = "Renamed \(volumeFormat) Image.\(fileExtension)"
                    message = "Save a separate image with the volume named “\(label)”. The files and partition map stay intact."
                        + (offer.isFixedVHD ? " The fixed VHD footer and disk identifier stay the same." : "")
                        + (offer.rawSourceFormat.map { " The \($0) source stays in place. The new copy is a raw image." } ?? "")
                        + (format == .apfs || format == .apfsCaseSensitive
                            ? " Apple’s filesystem checker verifies the copy. Use only one image at a time because both share APFS identifiers." : "")
                    prepare = { name, roots in
                        try await offer.prepareCopy(of: row, partition: selected, label: label, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                case .apfsHeaderRepair:
                    let recovery = try await RawDiskImageLayout.inspectAPFSHeaderRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let scratch: URL?
                    if recovery.usesAppleFileSystemCheck, recovery.partitionID != nil {
                        guard let directory = browser.developmentStateDirectory else { throw FileOperationFailure.unavailable }
                        try await AppStoragePreparation.owner(for: directory).prepare()
                        guard maySubmit() else { return }
                        scratch = directory
                    } else { scratch = nil }
                    suggestedName = "Rebuilt APFS Image.img"
                    let count = recovery.volumeCount == 1 ? "1 data volume" : "\(recovery.volumeCount.formatted()) data volumes"
                    let location = recovery.partitionID.map { "partition \($0)" } ?? "the standalone container"
                    message = "Rebuild the erased header in \(location) using checked APFS checkpoint \(recovery.transaction) for \(count). "
                        + "The separate image keeps the identifiers and bytes outside the repaired header."
                        + (recovery.rawSourceFormat.map { " The \($0) source stays in place. The new copy is a raw image." } ?? "")
                        + (recovery.usesAppleFileSystemCheck ? " Apple’s filesystem checker checks the copy before it is saved." : "")
                    prepare = { name, roots in
                        try await recovery.prepareCopy(of: row, named: name, observing: selection, excluding: roots,
                            using: engine, apfsVerificationDirectory: scratch)
                    }
                case .hfsHeaderRepair:
                    let repair = try await RawDiskImageLayout.inspectHFSHeaderRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let format = repair.format == .hfsX ? "HFSX" : "HFS+"
                    let side = repair.side == .primary ? "primary" : "alternate"
                    let location = repair.partitionID.map { " in partition \($0)" } ?? ""
                    suggestedName = "Rebuilt \(format) Image.img"
                    message = "Recover the erased \(side) header of “\(repair.volumeLabel)”\(location) using its surviving copy. "
                        + "Traverse checked the catalog and allocation layout. The new image changes only that header."
                    prepare = { name, roots in
                        try await repair.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .ext4SuperblockRepair:
                    let repair = try await RawDiskImageLayout.inspectExt4SuperblockRepair(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let copy = repair.group == 0 ? "primary superblock" : "backup superblock in block group \(repair.group)"
                    let location = repair.partitionID.map { " in partition \($0)" } ?? ""
                    suggestedName = "Rebuilt ext4 Image.img"
                    message = "Recover the erased \(copy) of “\(repair.volumeLabel)”\(location) from a checked surviving copy. "
                        + "The new image changes only that superblock and keeps the original image intact."
                        + (repair.rawSourceFormat.map { " Traverse writes a separate raw image from the checked \($0) guest." } ?? "")
                    prepare = { name, roots in
                        try await repair.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .guidGrowth, .guidShrink:
                    let shrinking = action == .guidShrink
                    let resize = try await RawDiskImageLayout.inspectCapacityResize(row, shrinking: shrinking,
                        excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let sizes = resize.sizesMiB
                    let current = FileSizeText.string(Int64(resize.byteCount))
                    let count = resize.partitionCount
                    let partitions = count == 1 ? "1 partition" : "\(count.formatted()) partitions"
                    let map = switch resize.scheme {
                    case .masterBootRecord: "MBR"
                    case .applePartitionMap: "Apple Partition Map"
                    default: "GUID"
                    }
                    let detail = shrinking ? "The smaller copy keeps the existing partitions and checks the unused tail for data before removing it."
                        : "The larger copy adds unallocated space and keeps the existing partitions and identifiers."
                    let chooser = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "This \(map) image is \(current) with \(partitions). \(detail)",
                        initial: String(shrinking ? sizes.upperBound : sizes.lowerBound), fieldLabel: "New image size (MiB)") { value in
                            Int(value).map(sizes.contains) == true ? nil
                                : "Enter a whole number from \(sizes.lowerBound) to \(sizes.upperBound) MiB."
                        }
                    guard let size = await chooser.choose(in: window).flatMap(Int.init), sizes.contains(size), maySubmit() else { return }
                    let suffix = resize.isFixedVHD ? ".vhd" : ".img"
                    suggestedName = (shrinking ? "Smaller Image" : "Expanded Image") + suffix
                    let outputKind = resize.savesRawFromWrapper ? "raw image" : "copy"
                    message = "Save the \(size.formatted()) MiB \(outputKind) beside the original image. The original will stay in place."
                        + (resize.isFixedVHD ? " The copy gets a new fixed VHD footer." : "")
                    prepare = { name, roots in
                        try await resize.prepareCopy(of: row, sizeMiB: size, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .fatGrowth, .fatShrink:
                    let growing = action == .fatGrowth
                    let resize = try await RawDiskImageLayout.inspectFATVolumeResize(row, direction: growing ? .grow : .shrink,
                        excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let current = FileSizeText.unsigned(resize.byteCount), sizes = resize.sizesMiB, format = resize.formatName
                    let detail = growing ? "The larger copy keeps its files and allocates new free clusters."
                        : "The smaller copy keeps its allocated clusters and removes only an empty tail."
                    let chooser = NativeTextInputSheet(title: "\(growing ? "Grow" : "Shrink") \(format) Volume", confirmTitle: "Continue",
                        message: "This standalone \(format) volume is \(current). \(detail)",
                        initial: String(growing ? sizes.lowerBound : sizes.upperBound), fieldLabel: "New image size (MiB)") { value in
                            Int(value).map(sizes.contains) == true ? nil
                                : "Enter a whole number from \(sizes.lowerBound) to \(sizes.upperBound) MiB."
                        }
                    guard let size = await chooser.choose(in: window).flatMap(Int.init), sizes.contains(size), maySubmit() else { return }
                    suggestedName = (growing ? "Larger " : "Smaller ") + format + " Volume.img"
                    let receipt = growing ? "The larger volume adds free space for files."
                        : "Traverse checks the removed bytes before publishing the copy."
                    message = "Save a \(size.formatted()) MiB \(format) image beside the original. \(receipt)"
                    prepare = { name, roots in
                        try await resize.prepareCopy(of: row, sizeMiB: size, named: name, observing: selection,
                            excluding: roots, using: engine)
                    }
                case .ext4Resize:
                    let resize = try await RawDiskImageLayout.inspectExt4VolumeResize(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let sizes = resize.sizesMiB
                    let current = FileSizeText.unsigned(resize.byteCount)
                    let files = resize.fileCount == 1 ? "1 file" : "\(resize.fileCount.formatted()) files"
                    let validate: (String) -> String? = { value in
                        guard let size = Int(value), sizes.contains(size) else {
                            return "Enter a whole number from \(sizes.lowerBound) to \(sizes.upperBound) MiB."
                        }
                        return UInt64(size) << 20 == resize.byteCount ? "Enter a different size for the new image." : nil
                    }
                    let chooser = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "This standalone ext4 volume is \(current) and contains \(files). The copy keeps their existing allocation.",
                        initial: "", fieldLabel: "New image size (MiB)",
                        hint: "\(sizes.lowerBound) to \(sizes.upperBound) MiB", validate: validate)
                    guard let value = await chooser.choose(in: window), validate(value) == nil, let size = Int(value), maySubmit() else { return }
                    suggestedName = "Resized ext4 Volume.img"
                    let check = UInt64(size) << 20 < resize.byteCount ? "Any removed space must be empty." : "The extra space is free."
                    message = "Save a \(size.formatted()) MiB ext4 image beside the original. \(check) The original stays in place."
                    prepare = { name, roots in
                        try await resize.prepareCopy(of: row, sizeMiB: size, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .exFATShrink, .exFATGrowth:
                    let growing = action == .exFATGrowth
                    let resize = try await RawDiskImageLayout.inspectExFATVolumeResize(row, direction: growing ? .grow : .shrink,
                        excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let sizes = resize.sizesMiB
                    let current = FileSizeText.unsigned(resize.byteCount)
                    let files = resize.fileCount == 1 ? "1 file" : "\(resize.fileCount.formatted()) files"
                    let detail = growing ? "The larger copy keeps those files and adds free space."
                        : "The smaller copy keeps their allocation and removes an empty tail."
                    let chooser = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "This standalone exFAT volume is \(current) and contains \(files). \(detail)",
                        initial: String(growing ? sizes.lowerBound : sizes.upperBound), fieldLabel: "New image size (MiB)") { value in
                            Int(value).map(sizes.contains) == true ? nil
                                : "Enter a whole number from \(sizes.lowerBound) to \(sizes.upperBound) MiB."
                        }
                    guard let size = await chooser.choose(in: window).flatMap(Int.init), sizes.contains(size), maySubmit() else { return }
                    suggestedName = growing ? "Larger exFAT Volume.img" : "Smaller exFAT Volume.img"
                    let report = growing ? "Traverse checks the rebuilt allocation records before publishing the copy."
                        : "Traverse checks the removed bytes before publishing the copy."
                    message = "Save a \(size.formatted()) MiB exFAT image beside the original. \(report)"
                    prepare = { name, roots in
                        try await resize.prepareCopy(of: row, sizeMiB: size, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .exFATPartitionGrowth, .exFATPartitionShrink, .fatPartitionGrowth, .fatPartitionShrink,
                        .ext4PartitionGrowth, .ext4PartitionShrink:
                    let growing = [.exFATPartitionGrowth, .fatPartitionGrowth, .ext4PartitionGrowth].contains(action)
                    let offer: RawDiskImageLayout.PartitionResize
                    if action == .fatPartitionShrink || action == .fatPartitionGrowth {
                        offer = try await RawDiskImageLayout.inspectFATPartitionResize(row,
                            direction: growing ? .grow : .shrink, excluding: initialRoots, retaining: access)
                    } else {
                        let format: RawDiskImageLayout.PartitionResize.Format = switch action {
                        case .ext4PartitionGrowth, .ext4PartitionShrink: .ext4
                        default: .exFAT
                        }
                        offer = try await RawDiskImageLayout.inspectPartitionResize(row, format: format,
                            direction: growing ? .grow : .shrink, excluding: initialRoots, retaining: access)
                    }
                    guard maySubmit(), let first = offer.choices.first else { return }
                    let caption = NSTextField(labelWithString: "Partition in the original image")
                    let menu = NSPopUpButton(frame: .zero)
                    menu.setAccessibilityLabel(caption.stringValue)
                    menu.addItems(withTitles: offer.choices.map { choice in
                        let partition = choice.partition
                        let fat = partition.fat16BootRecord?.volumeLabel ?? partition.fat32BootRecord?.volumeLabel
                        let label = partition.guidEntry?.name ?? fat ?? partition.exFATBootRecord?.rootMetadata?.volumeLabel
                            ?? partition.ext4Superblock?.volumeLabel
                        let name = label.map { " · \($0)" } ?? ""
                        let size = FileSizeText.unsigned(UInt64(partition.bytes.count))
                        return "Partition \(partition.id)\(name) · \(choice.formatName) · \(size)"
                    })
                    @MainActor func selectedChoice() -> RawDiskImageLayout.PartitionResize.Choice? {
                        let index = menu.indexOfSelectedItem
                        return offer.choices.indices.contains(index) ? offer.choices[index] : nil
                    }
                    let controls = NSStackView(views: [caption, menu])
                    controls.orientation = .vertical
                    controls.alignment = .leading
                    let map = offer.scheme == .guid ? "GUID" : "MBR"
                    let review = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: growing ? "Grow this partition into the adjacent empty space of a separate \(map) image."
                            : "Free the partition’s empty tail as unallocated space in a separate \(map) image.",
                        initial: String(growing ? first.sizesMiB.lowerBound : first.sizesMiB.upperBound), fieldLabel: "New partition size (MiB)",
                        additionalControl: controls) { value in
                            guard let sizes = selectedChoice()?.sizesMiB else { return "Choose a partition." }
                            return Int(value).map(sizes.contains) == true ? nil
                                : "Enter a whole number from \(sizes.lowerBound) to \(sizes.upperBound) MiB."
                        }
                    menu.target = review
                    menu.action = #selector(NativeTextInputSheet.refreshValidation)
                    guard let size = await review.choose(in: window).flatMap(Int.init), maySubmit(),
                          let chosen = selectedChoice(), chosen.sizesMiB.contains(size) else { return }
                    suggestedName = (growing ? "Grown " : "Shrunk ") + chosen.formatName + " Partition Image" + (offer.isFixedVHD ? ".vhd" : ".img")
                    let files = chosen.fileCount.map { $0 == 1 ? "1 file" : "\($0.formatted()) files" } ?? "existing data"
                    let verb = growing ? "Grow" : "Shrink"
                    message = "\(verb) Partition \(chosen.partition.id) to \(size.formatted()) MiB in a separate image. "
                        + "Traverse keeps its \(files), the other partitions and the disk capacity."
                        + (offer.isFixedVHD ? " The copy keeps the fixed VHD footer and disk identifier." : "")
                        + (offer.sourceIsDMG ? " The new file is a raw image." : "")
                    prepare = { name, roots in
                        try await offer.prepareCopy(of: row, partition: chosen.partition.id, sizeMiB: size, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                case .guidSectorConversion:
                    let conversion = try await RawDiskImageLayout.inspectGUIDSectorConversion(row, excluding: initialRoots,
                        retaining: access)
                    guard maySubmit() else { return }
                    let source = conversion.sourceSectorBytes == 512 ? "512 bytes" : "4 KiB"
                    let target = conversion.outputSectorBytes == 512 ? "512 bytes" : "4 KiB"
                    suggestedName = conversion.outputSectorBytes == 512 ? "512-byte GUID Image.img" : "4 KiB GUID Image.img"
                    message = "Change the logical sector size from \(source) to \(target) in a separate image. "
                        + "Partition data and identifiers stay intact. Set your disk image reader to \(target) to use the copy."
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .mbrConversion:
                    suggestedName = "GUID Image.img"
                    if let appleMap = try await RawDiskImageLayout.inspectAppleMapConversion(row, excluding: initialRoots, retaining: access) {
                        guard maySubmit() else { return }
                        let size = FileSizeText.unsigned(appleMap.outputByteCount)
                        let count = appleMap.partitionCount
                        let volumes = count == 1 ? "1 Mac OS Extended volume" : "\(count.formatted()) Mac OS Extended volumes"
                        message = "Convert the Apple Partition Map to a GUID table in a separate \(size) raw data image. It keeps \(volumes) at their original positions."
                            + (appleMap.sourceContainer.map { " The \($0) source stays in place." } ?? "")
                        prepare = { name, roots in
                            try await appleMap.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                        }
                    } else if let extended = try await RawDiskImageLayout.inspectExtendedMBRConversion(row, excluding: initialRoots, retaining: access) {
                        guard maySubmit() else { return }
                        let size = FileSizeText.unsigned(extended.outputByteCount)
                        let count = extended.logicalPartitionCount
                        let logical = count == 1 ? "1 logical volume" : "\(count.formatted()) logical volumes"
                        message = "Save a separate \(size) raw data image with a new GUID table. It keeps \(extended.partitionCount.formatted()) checked volumes, including \(logical), at their original positions. Keep the original MBR image for any existing system or firmware setup."
                            + (extended.sourceContainer.map { " The \($0) source stays in place." } ?? "")
                        prepare = { name, roots in
                            try await extended.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                        }
                    } else {
                        guard maySubmit() else { return }
                        let conversion = try await RawDiskImageLayout.inspectPrimaryMBRConversion(row, excluding: initialRoots, retaining: access)
                        guard maySubmit() else { return }
                        let size = FileSizeText.unsigned(conversion.outputByteCount)
                        let partitions = conversion.partitionCount == 1 ? "1 partition" : "\(conversion.partitionCount.formatted()) partitions"
                        message = "Save a separate \(size) raw image with a new GUID partition table. The copy keeps the data, positions, and filesystem identifiers of \(partitions)."
                            + (conversion.sourceContainer.map { " The \($0) source stays in place." } ?? "")
                        prepare = { name, roots in
                            try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                        }
                    }
                case .guidToMBR:
                    let conversion = try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = conversion.isFixedVHD ? "MBR Image.vhd" : "MBR Image.img"
                    let partitions = conversion.partitionCount == 1 ? "1 data partition" : "\(conversion.partitionCount.formatted()) data partitions"
                    let container = conversion.isFixedVHD ? "fixed VHD" : "raw image"
                    message = "Save a separate MBR \(container) with \(partitions) at their existing positions. "
                        + "The copy keeps the filesystem bytes. GUID partition names and identifiers stay in the original."
                        + (conversion.rawSourceFormat.map { " The \($0) source stays in place." } ?? "")
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .fixedVHDConversion:
                    let conversion = try await RawDiskImageLayout.inspectFixedVHDConversion(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = conversion.sourceIsVHD ? "Raw Image Copy.img" : "Fixed VHD Copy.vhd"
                    let format = conversion.sourceIsVHD ? "raw" : "fixed VHD"
                    let size = FileSizeText.unsigned(conversion.byteCount)
                    message = "Save a separate \(format) copy with the same \(size) of disk data, partitions, and filesystem IDs."
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .vhdxRawCopy:
                    let conversion = try await VHDXDiskImage.inspectRawCopy(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Raw VHDX Copy.img"
                    let size = FileSizeText.unsigned(conversion.metadata.capacity)
                    let sector = conversion.metadata.logicalSectorBytes == 4_096 ? "4 KiB" : "512-byte"
                    message = "Save a separate \(size) raw image with \(sector) logical sectors. "
                        + "The copy keeps the virtual disk data and fills unallocated blocks with zeros."
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .vhdxFixedCopy:
                    let conversion = try await VHDXDiskImage.inspectFixedCopy(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "Fixed VHDX Copy.vhdx"
                    let size = FileSizeText.unsigned(conversion.capacity)
                    let sector = conversion.logicalSectorBytes == 4_096 ? "4 KiB" : "512-byte"
                    message = "Save a separate fixed VHDX with \(size) of disk data and \(sector) logical sectors. "
                        + "The disk keeps its contents and partition layout."
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .qcow2Conversion:
                    let conversion = try await QCOW2Conversion.inspect(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let bytes = FileSizeText.unsigned(conversion.capacity)
                    suggestedName = conversion.sourceIsQCOW2 ? "Raw QCOW2 Copy.img" : "QCOW2 Copy.qcow2"
                    message = conversion.sourceIsQCOW2
                        ? "Save a separate raw image with the same \(bytes) of virtual disk data. Unallocated blocks read back as zeros."
                        : "Save a separate, self-contained QCOW2 image with the same \(bytes) of disk data."
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .readOnlyDMGConversion:
                    let conversion = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = conversion.sourceIsDMG ? "Raw Disk Copy.img" : "Read-Only Disk Copy.dmg"
                    let format = conversion.sourceIsDMG ? "raw" : "read-only DMG"
                    let size = FileSizeText.unsigned(conversion.byteCount)
                    message = "Save a \(format) copy with the same \(size) of disk data. Traverse checks the complete data checksum before creating the final file."
                    prepare = { name, roots in
                        try await conversion.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .volumeWrapping:
                    let wrapped = try await RawDiskImageLayout.inspectVolumeGUIDCopy(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    suggestedName = "GUID Volume.img"
                    let size = FileSizeText.unsigned(wrapped.outputByteCount)
                    let detail = wrapped.adjustsBootOffsets
                        ? "The copy updates boot offsets for the new partition and keeps the filesystem identifiers and file data."
                        : "The copy keeps the filesystem identifiers of the original."
                    let geometry = wrapped.logicalSectorBytes == 4_096 ? " with 4 KiB logical sectors" : ""
                    message = "Copy the checked \(wrapped.filesystem) volume into a separate \(size) GUID image\(geometry). " + detail
                    prepare = { name, roots in
                        try await wrapped.prepareCopy(of: row, named: name, observing: selection, excluding: roots, using: engine)
                    }
                case .partitionNaming:
                    let offer = try await RawDiskImageLayout.inspectPartitionNames(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let caption = NSTextField(labelWithString: "Partition in the original image")
                    let menu = NSPopUpButton(frame: .zero)
                    menu.setAccessibilityLabel(caption.stringValue)
                    menu.addItems(withTitles: offer.partitions.map { partition in
                        let name = offer.currentName(for: partition.id).flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
                        let size = FileSizeText.unsigned(partition.bytes.upperBound - partition.bytes.lowerBound)
                        return "Partition \(partition.id)\(name) · \(size)"
                    })
                    @MainActor func selectedPartition() -> RawDiskImageLayout.Partition? {
                        let index = menu.indexOfSelectedItem
                        return offer.partitions.indices.contains(index) ? offer.partitions[index] : nil
                    }
                    let controls = NSStackView(views: [caption, menu])
                    controls.orientation = .vertical
                    controls.alignment = .leading
                    let table = offer.isApplePartitionMap ? "Apple Partition Map" : "GUID partition table"
                    let hint = offer.isApplePartitionMap ? "Enter a different name (up to 31 printable ASCII characters)."
                        : "Enter a different partition name (up to 35 UTF-16 units)."
                    let review = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "Change the name stored in the \(table) of a separate image. Its filesystem name and data stay the same.",
                        initial: "", fieldLabel: "New partition name", additionalControl: controls) { label in
                            guard let partition = selectedPartition() else { return "Choose a partition." }
                            return offer.accepts(label, for: partition.id) ? nil : hint
                        }
                    menu.target = review
                    menu.action = #selector(NativeTextInputSheet.refreshValidation)
                    guard let label = await review.choose(in: window), maySubmit(), let chosen = selectedPartition(),
                          offer.accepts(label, for: chosen.id) else { return }
                    let fileExtension = offer.isFixedVHD ? "vhd" : "img"
                    suggestedName = "Renamed Partition Image.\(fileExtension)"
                    let details = if let format = offer.rawCopySourceFormat {
                        " The copy is a raw image with the original \(format)’s disk data."
                    } else if offer.isFixedVHD { " The fixed VHD footer and disk identifier stay the same." } else { "" }
                    message = "Save a separate image with Partition \(chosen.id) named “\(label)”." + details
                    prepare = { name, roots in
                        try await offer.prepareCopy(of: row, partition: chosen.id, label: label, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                case .partitionMoving:
                    let offer = try await RawDiskImageLayout.inspectPartitionMove(row, excluding: initialRoots, retaining: access)
                    guard maySubmit(), let first = offer.partitions.first else { return }
                    let partition: RawDiskImageLayout.Partition?
                    if offer.partitions.count == 1 { partition = first }
                    else {
                        let options = offer.partitions.map { item in
                            let label = item.guidEntry?.name.map { " · \($0)" } ?? ""
                            return NativeChoiceSheet<RawDiskImageLayout.Partition>.Row(title: "Partition \(item.id)\(label)",
                                detail: FileSizeText.unsigned(UInt64(item.bytes.count)), value: item)
                        }
                        partition = await NativeChoiceSheet(title: action.title, heading: "Choose a Partition",
                            confirm: "Continue", rows: options).choose(in: window, allowingControlledVerification: browser.isControlledVerification)
                    }
                    guard let partition, maySubmit() else { return }
                    let locations = offer.destinations(for: partition.id).map { extent in
                        NativeChoiceSheet<Range<UInt64>>.Row(title: "Start at \(extent.lowerBound >> 20) MiB",
                            detail: "Unallocated range for \(FileSizeText.unsigned(UInt64(extent.count))) of partition data.", value: extent)
                    }
                    guard let destination = await NativeChoiceSheet(title: action.title, heading: "Choose Unallocated Space",
                        confirm: "Continue", rows: locations).choose(in: window, allowingControlledVerification: browser.isControlledVerification),
                          maySubmit() else { return }
                    suggestedName = offer.isFixedVHD ? "Moved Partition.vhd" : "Moved Partition.img"
                    let layout = offer.rawCopySourceFormat.map { " The new file is a raw image with the original \($0)’s disk data." } ?? ""
                    message = "Move Partition \(partition.id) to \(destination.lowerBound >> 20) MiB in a separate image. Traverse checks that the receiving space contains only zero bytes. The original image stays in place." + layout
                    prepare = { name, roots in
                        try await offer.prepareCopy(of: row, partition: partition.id, to: destination, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                case .volumeFormatting:
                    let offer = try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(row, excluding: initialRoots, retaining: access)
                    guard maySubmit() else { return }
                    let formats = offer.formats
                    let popup = NSPopUpButton(frame: .zero)
                    popup.setAccessibilityLabel("New volume format")
                    popup.addItems(withTitles: formats.map(\.rawValue))
                    if let previous = offer.sourceFormat, formats.contains(previous) { popup.selectItem(withTitle: previous.rawValue) }
                    let allocationFields = DiskImageAPFSAllocationFields()
                    var reviewControls: [NSView] = [NSTextField(labelWithString: "New volume format"), popup, allocationFields.view]
                    let alternative = offer.alternativeContainer
                    let wrapOutput = alternative.map {
                        NSButton(checkboxWithTitle: $0 == .qcow2 ? "Save as QCOW2" : "Save as a \($0.title)",
                            target: nil, action: nil)
                    }
                    if let wrapOutput { reviewControls.append(wrapOutput) }
                    let controls = NSStackView(views: reviewControls)
                    controls.orientation = .vertical
                    controls.alignment = .leading
                    controls.spacing = InterfaceMetrics.points(3)
                    controls.detachesHiddenViews = false
                    let capacity = diskImagePartitionSize(offer.byteCount)
                    let source = if offer.isZeroFilled { "the selected zero-filled \(offer.sourceContainer ?? "raw") image" }
                        else if let container = offer.sourceContainer { "the \(offer.sourceName) volume in the selected \(container)" }
                        else { "the selected \(offer.sourceName) image" }
                    let review = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "Create a separate empty \(capacity) volume beside \(source).",
                        initial: "Data", fieldLabel: "New volume name", additionalControl: controls) { label in
                            guard formats.indices.contains(popup.indexOfSelectedItem) else { return "Choose a volume format." }
                            let format = formats[popup.indexOfSelectedItem]
                            guard format.volumeName(label) != nil else { return "Enter a supported volume name." }
                            return allocationFields.forPartition(format: format, capacity: offer.byteCount) == nil
                                ? DiskImageAPFSAllocationFields.issue : nil
                        }
                    popup.target = allocationFields
                    popup.action = #selector(DiskImageAPFSAllocationFields.formatChanged(_:))
                    allocationFields.sheet = review
                    allocationFields.delegate(to: review)
                    allocationFields.formatChanged(popup)
                    guard let label = await review.choose(in: window), maySubmit(), formats.indices.contains(popup.indexOfSelectedItem)
                    else { return }
                    let format = formats[popup.indexOfSelectedItem]
                    guard let volume = format.volumeName(label),
                          let allocation = allocationFields.forPartition(format: format, capacity: offer.byteCount) else { return }
                    let container = wrapOutput?.state == .on ? alternative : nil
                    suggestedName = (offer.isZeroFilled ? "Formatted Volume." : "Reformatted Volume.") + (container?.rawValue ?? "img")
                    let fileType = container?.title ?? "raw image"
                    message = "Save a separate \(capacity) \(fileType) with an empty \(format.rawValue) volume named “\(volume)”. The original image stays in place."
                        + DiskImageAPFSAllocationFields.description(allocation)
                    prepare = { name, roots in
                        try await offer.prepareCopy(of: row, format: format, label: volume, apfsAllocation: allocation,
                            outputContainer: container, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                case .partitionFormatting, .partitionRemoval:
                    let offer = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: initialRoots,
                        retaining: access, includingUnformatted: true)
                    guard maySubmit() else { return }
                    let fileExtension = offer.isFixedVHD ? "vhd" : "img"
                    let formatNote = if let format = offer.rawSourceFormat { " The copy is a raw image with the original \(format)’s other disk data." }
                        else if offer.isFixedVHD { " The fixed VHD footer and disk identifier stay the same." } else { "" }
                    let eligible = action == .partitionRemoval ? offer.removable : offer.partitions
                    guard !eligible.isEmpty else { throw RawDiskImageLayout.Failure.unsupported }
                    let partitionLabel = NSTextField(labelWithString: "Partition in the original image")
                    let partitions = NSPopUpButton(frame: .zero)
                    partitions.setAccessibilityLabel(partitionLabel.stringValue)
                    partitions.addItems(withTitles: eligible.map { part in
                        let start = diskImagePartitionSize(part.bytes.lowerBound)
                        let capacity = diskImagePartitionSize(part.bytes.upperBound - part.bytes.lowerBound)
                        let name = (part.guidEntry?.name ?? part.fat16BootRecord?.volumeLabel ?? part.fat32BootRecord?.volumeLabel
                            ?? part.exFATBootRecord?.rootMetadata?.volumeLabel ?? part.hfsVolumeHeader?.checkedCatalog?.volumeLabel
                            ?? part.ext4Superblock?.volumeLabel).map { " · \($0)" } ?? ""
                        let status = offer.unformattedPartitionIDs.contains(part.id) ? " · Unformatted" : ""
                        return "Partition \(part.id)\(name)\(status) · \(capacity) at \(start)"
                    })
                    if action == .partitionRemoval {
                        let review = NSAlert()
                        review.messageText = "Remove Partition in New Image?"
                        review.informativeText = "The selected partition’s space becomes unallocated and empty in the new image. The original image keeps the partition and its files."
                        partitions.frame = .init(x: 0, y: 0, width: InterfaceMetrics.points(390), height: partitions.fittingSize.height)
                        review.accessoryView = partitions
                        review.addButton(withTitle: "Continue")
                        review.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                        let answer = await withTaskCancellationHandler {
                            await review.beginSheetModal(for: window)
                        } onCancel: {
                            Task { @MainActor in
                                if window.attachedSheet === review.window { window.endSheet(review.window, returnCode: .cancel) }
                            }
                        }
                        guard answer == .alertFirstButtonReturn, maySubmit(), eligible.indices.contains(partitions.indexOfSelectedItem) else { return }
                        let removed = eligible[partitions.indexOfSelectedItem]
                        let size = diskImagePartitionSize(removed.bytes.upperBound - removed.bytes.lowerBound)
                        suggestedName = "Image with Unallocated Space.\(fileExtension)"
                        message = "Save a separate image with Partition \(removed.id) removed. Its \(size) will be empty unallocated space." + formatNote
                        prepare = { name, roots in
                            try await offer.prepareCopyRemoving(removed.id, from: row, named: name,
                                observing: selection, excluding: roots, using: engine)
                        }
                        break
                    }
                    let formatLabel = NSTextField(labelWithString: "New volume format")
                    let formats = DiskImagePartitionFormats(partitions, offer: offer)
                    let controls = NSStackView(views: [partitionLabel, partitions, formatLabel, formats.popup, formats.allocation.view])
                    controls.orientation = .vertical
                    controls.alignment = .leading
                    controls.spacing = InterfaceMetrics.points(3)
                    controls.detachesHiddenViews = false
                    let review = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: "The new image will have an empty volume in place of the selected partition. The original image and its data stay in place.",
                        initial: "Data", fieldLabel: "New volume name", additionalControl: controls) { label in
                            guard let selection = formats.selection else { return "Choose a format that fits this partition." }
                            guard formats.allocation.forPartition(format: selection.format, capacity: UInt64(selection.partition.bytes.count)) != nil
                            else { return DiskImageAPFSAllocationFields.issue }
                            return selection.format.volumeName(label) == nil ? "Enter a supported volume name." : nil
                        }
                    formats.sheet = review
                    formats.allocation.delegate(to: review)
                    guard let label = await review.choose(in: window), maySubmit(), let chosenFormat = formats.selection else { return }
                    let (chosen, format) = chosenFormat
                    guard let volume = format.volumeName(label),
                          let allocation = formats.allocation.forPartition(format: format, capacity: UInt64(chosen.bytes.count)) else { return }
                    suggestedName = "Reformatted Image.\(fileExtension)"
                    message = "Save a separate image with an empty \(format.rawValue) volume “\(volume)” in Partition \(chosen.id)."
                        + DiskImageAPFSAllocationFields.description(allocation) + formatNote
                    prepare = { name, roots in
                        try await offer.prepareCopy(of: row, partition: chosen.id, format: format, label: volume,
                            apfsAllocation: allocation, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                case .partitionAddition:
                    let addition = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: initialRoots, retaining: access)
                    guard maySubmit(), let first = addition.spaces.first else { return }
                    let exactRange = first.exactByteCount != nil
                    let spaceCaption = NSTextField(labelWithString: "Unallocated space")
                    let spacePopup = NSPopUpButton(frame: .zero)
                    spacePopup.setAccessibilityLabel(spaceCaption.stringValue)
                    spacePopup.addItems(withTitles: addition.spaces.map { space in
                        if let bytes = space.exactByteCount {
                            "\(FileSizeText.unsigned(bytes)) at \(FileSizeText.unsigned(space.startByte))"
                        } else {
                            "Starts at \((space.startByte >> 20).formatted()) MiB · Up to \(space.maximumSizeMiB.formatted()) MiB"
                        }
                    })
                    @MainActor func currentSpace() -> RawDiskImageLayout.PartitionAddition.Space? {
                        let index = spacePopup.indexOfSelectedItem
                        return addition.spaces.indices.contains(index) ? addition.spaces[index] : nil
                    }
                    let label = exactRange ? nil : NSTextField(string: "Data")
                    let labelCaption = NSTextField(labelWithString: "Volume name")
                    let formatCaption = NSTextField(labelWithString: "Volume format")
                    label?.setAccessibilityLabel(labelCaption.stringValue)
                    let choices = addition.formats
                    let popup = NSPopUpButton(frame: .zero)
                    popup.addItems(withTitles: choices.map(\.rawValue))
                    let offersEFI = addition.spaces.contains(where: addition.canAddEFISystemPartition(in:))
                    if offersEFI { popup.addItem(withTitle: "EFI System Partition") }
                    @MainActor func isEFISelected() -> Bool { offersEFI && popup.indexOfSelectedItem == choices.count }
                    popup.setAccessibilityLabel(formatCaption.stringValue)
                    let locationControls: [NSView] = addition.spaces.count > 1 ? [spaceCaption, spacePopup] : []
                    let nameControls: [NSView] = label.map { [labelCaption, $0] } ?? []
                    let allocationFields = DiskImageAPFSAllocationFields()
                    let allocationControls: [NSView] = choices.contains(where: { DiskImageAPFSAllocationFields.applies(to: $0) })
                        ? [allocationFields.view] : []
                    let labelControl = NSStackView(views: locationControls + [formatCaption, popup] + nameControls + allocationControls)
                    labelControl.orientation = .vertical
                    labelControl.alignment = .leading
                    labelControl.spacing = InterfaceMetrics.points(3)
                    labelControl.detachesHiddenViews = false
                    label?.widthAnchor.constraint(equalTo: labelControl.widthAnchor).isActive = true
                    allocationFields.formatChanged(popup)
                    let location = addition.spaces.count == 1 ? " starting at \((first.startByte >> 20).formatted()) MiB" : ""
                    let detail: String
                    if let bytes = first.exactByteCount {
                        let space = addition.spaces.count == 1 ? "the \(FileSizeText.unsigned(bytes)) free range" : "an entire free range"
                        detail = "Use \(space) for an empty HFS volume. Existing partitions stay in place."
                    } else { detail = "Add an empty volume to unallocated space\(location). Existing partitions stay in place." }
                    let chooser = NativeTextInputSheet(title: action.title, confirmTitle: "Continue",
                        message: detail, initial: exactRange ? "Data" : String(first.minimumSizeMiB),
                        fieldLabel: exactRange ? "Volume name" : "Partition size (MiB)", additionalControl: labelControl) { value in
                            guard let space = currentSpace() else { return "Choose an unallocated range." }
                            if isEFISelected() {
                                return addition.canAddEFISystemPartition(in: space)
                                    ? nil : "Choose a range with at least \(addition.efiSystemPartitionMiB) MiB free."
                            }
                            guard choices.indices.contains(popup.indexOfSelectedItem) else { return "Choose a volume format." }
                            let format = choices[popup.indexOfSelectedItem]
                            guard let sizes = addition.sizes(for: format, in: space) else {
                                return "Choose a range large enough for \(format.rawValue)."
                            }
                            let bytes: UInt64
                            if let exact = space.exactByteCount { bytes = exact }
                            else if let size = DiskImageAPFSAllocationFields.enteringMiB(value), sizes.contains(size) { bytes = UInt64(size) << 20 }
                            else {
                                return "Enter a whole number from \(sizes.lowerBound) to \(sizes.upperBound) MiB."
                            }
                            guard allocationFields.forPartition(format: format, capacity: bytes) != nil else { return DiskImageAPFSAllocationFields.issue }
                            return format.volumeName(label?.stringValue ?? value) == nil ? "Enter a volume name supported by \(format.rawValue)." : nil
                        }
                    label?.delegate = chooser
                    spacePopup.target = chooser
                    spacePopup.action = #selector(NativeTextInputSheet.refreshValidation)
                    allocationFields.sheet = chooser
                    allocationFields.delegate(to: chooser)
                    if offersEFI {
                        allocationFields.onFormatChange = { [weak chooser, weak label] sender in
                            let efi = sender.indexOfSelectedItem == choices.count
                            label?.isEnabled = !efi
                            chooser?.setFixedInput(efi ? String(addition.efiSystemPartitionMiB) : nil)
                        }
                    }
                    popup.target = allocationFields
                    popup.action = #selector(DiskImageAPFSAllocationFields.formatChanged(_:))
                    guard let value = await chooser.choose(in: window), maySubmit(), let space = currentSpace() else { return }
                    let fileExtension = addition.isFixedVHD ? "vhd" : "img"
                    let formatNote = if let format = addition.rawSourceFormat { " The copy is a raw image with the existing \(format) partitions." }
                        else if addition.isFixedVHD { " The fixed VHD footer and disk identifier stay the same." } else { "" }
                    if isEFISelected() {
                        guard addition.canAddEFISystemPartition(in: space) else { return }
                        suggestedName = "Image with EFI Partition.\(fileExtension)"
                        message = "Add a \(addition.efiSystemPartitionMiB) MiB FAT32 EFI System Partition to the separate image. It contains an empty EFI directory. The existing partition identifiers stay the same. Use one image at a time."
                            + formatNote
                        prepare = { name, roots in
                            try await addition.prepareEFISystemPartitionCopy(of: row, in: space, named: name,
                                observing: selection, excluding: roots, using: engine)
                        }
                        break
                    }
                    guard choices.indices.contains(popup.indexOfSelectedItem) else { return }
                    let format = choices[popup.indexOfSelectedItem]
                    let size = exactRange ? nil : DiskImageAPFSAllocationFields.enteringMiB(value)
                    guard let sizes = addition.sizes(for: format, in: space), exactRange || size.map(sizes.contains) == true else { return }
                    let bytes = space.exactByteCount ?? UInt64(size ?? 0) << 20
                    guard let volume = format.volumeName(label?.stringValue ?? value),
                          let allocation = allocationFields.forPartition(format: format, capacity: bytes) else { return }
                    suggestedName = "Partitioned Image.\(fileExtension)"
                    let capacity = space.exactByteCount.map(FileSizeText.unsigned) ?? "\((size ?? 0).formatted()) MiB"
                    let start = FileSizeText.unsigned(space.startByte)
                    message = "Save a separate image with the \(capacity) \(format.rawValue) volume “\(volume)” starting at \(start). Traverse checks the entire selected range for old data."
                        + DiskImageAPFSAllocationFields.description(allocation) + formatNote
                    prepare = { name, roots in
                        try await addition.prepareCopy(of: row, in: space, format: format, label: volume, sizeMiB: size,
                            apfsAllocation: allocation, named: name,
                            observing: selection, excluding: roots, using: engine)
                    }
                }
            } catch {
                guard maySubmit(), !(error is CancellationError) else { return }
                if action == .guidRecovery, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "The GUID partition table could not be rebuilt"
                    alert.informativeText = "Choose a raw .img with one valid GUID table and an erased counterpart, or matching tables with one invalid header checksum."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .guidGrowth, error is RawDiskImageLayout.Failure || error is VHDXDiskImage.Failure {
                    let alert = NSAlert()
                    alert.messageText = "This GUID image could not be grown"
                    alert.informativeText = "Choose a supported disk image with two matching, standard GUID tables and room to grow within 1 GiB."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .guidShrink, error is RawDiskImageLayout.Failure || error is VHDXDiskImage.Failure {
                    let alert = NSAlert()
                    alert.messageText = "This GUID image could not be shrunk"
                    alert.informativeText = "Choose a supported disk image with two matching, standard GUID tables and enough unallocated space after its last partition."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .mbrConversion, error is RawDiskImageLayout.Failure || error is VHDXDiskImage.Failure {
                    let alert = NSAlert()
                    alert.messageText = "This partition map could not be converted"
                    alert.informativeText = "Choose a checked MBR data image or an Apple Partition Map with supported Mac OS Extended data volumes. Traverse accepts eligible raw images and supported VHD, VHDX and QCOW2 formats. The new GUID image needs room for both tables within 1 GiB."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .fixedVHDConversion, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "This disk image could not be converted"
                    alert.informativeText = "Choose a checked raw or fixed VHD image with 512-byte sectors, a GUID or primary MBR partition map, and room for a copy within 1 GiB."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .vhdxRawCopy {
                    let alert = NSAlert()
                    alert.messageText = "This VHDX could not be converted"
                    if (error as? VHDXDiskImage.Failure) == .pendingLog {
                        alert.informativeText = "The VHDX has a pending log. Close it cleanly in the application that manages it, then try again."
                    } else {
                        alert.informativeText = "Choose a local fixed or dynamic VHDX up to 1 GiB that has matching metadata and no parent or pending changes."
                    }
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .vhdxFixedCopy {
                    let alert = NSAlert()
                    alert.messageText = "This raw image could not be converted"
                    alert.informativeText = "Choose a local raw .img or .raw file with a checked volume or partition map, 512-byte or 4 KiB sectors, and room for a VHDX copy within 1 GiB."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .qcow2Conversion {
                    let alert = NSAlert()
                    alert.messageText = "This disk image could not be converted"
                    alert.informativeText = "Choose a checked raw image with 512-byte logical sectors or a standalone, uncompressed QCOW2. The source and new image must each fit within 1 GiB."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .volumeWrapping, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "This volume could not be copied into a GUID image"
                    alert.informativeText = "Choose a checked standalone APFS, HFS+, HFSX, ext4, FAT16, FAT32 or exFAT volume that fits in a 1 GiB GUID image."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .partitionNaming, error is RawDiskImageLayout.Failure || error is VHDXDiskImage.Failure {
                    let alert = NSAlert()
                    alert.messageText = "No checked data partition could be renamed"
                    alert.informativeText = "Choose a supported detached image with an identified GUID data partition or an ordinary HFS partition in an Apple Partition Map."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .partitionMoving, error is RawDiskImageLayout.Failure || error as? FileOperationFailure == .sourceChanged {
                    let alert = NSAlert()
                    alert.messageText = "A partition could not be moved"
                    alert.informativeText = "Choose a supported data partition with enough zero-filled space in its image. Apple Partition Map needs an eligible HFS volume and an explicit free entry. If the image changed, select it again."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .partitionAddition, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "A partition could not be added"
                    alert.informativeText = "Choose a checked disk image with an unused entry and at least 64 MiB of aligned unallocated space. A raw or fixed VHD Apple Partition Map image can use a checked free entry of that size."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .partitionFormatting, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "No supported partition could be formatted"
                    alert.informativeText = "Choose an eligible data partition in a checked disk image. A raw or fixed VHD Apple Partition Map needs an HFS volume. The selected partition needs at least 64 MiB."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .volumeFormatting, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "This volume could not be formatted in a new image"
                    alert.informativeText = "Choose a checked standalone data volume or a completely blank disk image from 64 MiB to 1 GiB. The new format goes in a separate copy."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .ext4SuperblockRepair {
                    let alert = NSAlert()
                    alert.messageText = "The ext4 superblock could not be rebuilt"
                    alert.informativeText = "Choose a detached raw ext4 image with one completely erased superblock and a matching backup layout. Traverse checks the surviving headers and allocation before making a copy."
                    _ = await alert.beginSheetModal(for: window)
                } else if action == .partitionRemoval, error is RawDiskImageLayout.Failure {
                    let alert = NSAlert()
                    alert.messageText = "No supported partition could be removed"
                    alert.informativeText = "Choose an eligible data partition in a checked disk image. A raw or fixed VHD Apple Partition Map needs an HFS volume. A primary MBR image needs at least two partitions."
                    _ = await alert.beginSheetModal(for: window)
                } else {
                    browser.showOperationError(FileOperationFailure.unsupported)
                }
                return
            }
            let suffix = "." + URL(fileURLWithPath: suggestedName).pathExtension
            let name = await browser.promptForName(title: action.title, initial: suggestedName, message: message) {
                let valid = suffix == ".vhdx" ? VHDXDiskImage.acceptsFixedCopyName($0)
                    : suffix == ".qcow2" ? QCOW2Conversion.acceptsNewQCOW2Name($0)
                        : $0.lowercased().hasSuffix(suffix) && BlankDiskImageOptions.maximumSizeMiB(forFilename: $0) != nil
                return valid ? nil : "Enter a filename ending in \(suffix)."
            }
            guard let name, maySubmit(), browser.startOperationPresentation(action.progress, delaysIndicator: true) else { return }
            let owner = browser.operationPresentationID
            browser.operationTask = Task { [weak browser, access] in
                guard let browser else { return }
                defer {
                    withExtendedLifetime(access) {}
                    if browser.operationPresentationID == owner { browser.finishOperationPresentation() }
                }
                do {
                    try await browser.operationCoordinator.prepareOperationState(for: engine)
                    guard maySubmit() else { return }
                    let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                    let plan = try await prepare(name, roots)
                    guard maySubmit() else { await engine.discardUnusedReceivedFile(plan); return }
                    let result = await engine.performReceivedFile(plan, progress: browser.operationProgressSink)
                    browser.completeRecoverablePresentation(result, initiatingTab: tab, visit: visit, presentsResult: ownsVisit())
                } catch {
                    if ownsVisit(), !(error is CancellationError) { browser.showOperationError(error) }
                }
            }
        }
    }

    private func reviewNewDiskImage(including rows: [FileEntry]) {
        guard canCreateBlankDiskImage, let folder = location.directoryURL, let engine = recoverableFileOperations,
              let window = viewIfLoaded?.window, isControlledVerification || window.isKeyWindow else { return }
        let tab = activeID, visit = sessionID, initialRoots = chosenCloudRoots
        let inputURLs = rows.map(\.url)
        let involved = [folder] + inputURLs
        prepareOperation(observing: involved, directory: rows.isEmpty, preventingMaterialization: true) {
            [weak window] browser, selection, access in
            guard let window else { return }
            @MainActor func ownsVisit() -> Bool {
                !browser.isBrowserSuspended && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                    && browser.activeID == tab && browser.sessionID == visit && browser.isActiveCommandPane
                    && browser.location.directoryURL == folder && browser.recoverableFileOperations === engine
            }
            @MainActor func maySubmit() -> Bool {
                !Task.isCancelled && ownsVisit() && window.attachedSheet == nil
                    && (browser.isControlledVerification || window.isKeyWindow) && !browser.ordinaryOperationRequiresFinder(involved)
                    && (rows.isEmpty || browser.selectedItemCount == rows.count
                        && browser.orderedSelectedURLs(upTo: rows.count) == inputURLs)
            }
            guard maySubmit() else { return }
            let choice: (name: String, options: BlankDiskImageOptions)?
            if let prompt = browser.operationNamePrompt {
                choice = await prompt(rows.isEmpty ? "New Disk Image" : "Disk Image with Selected Files", "Untitled.img")
                    .map { ($0, .init(layout: rows.isEmpty ? .guid : .guidFAT32, size: .small)) }
            } else { choice = await BlankDiskImageCreation.choose(in: window, fileNames: inputURLs.map(\.lastPathComponent)) }
            guard let choice, maySubmit(), browser.startOperationPresentation("Creating disk image…", delaysIndicator: true) else { return }
            let owner = browser.operationPresentationID
            browser.operationTask = Task { [weak browser, access] in
                guard let browser else { return }
                defer {
                    withExtendedLifetime(access) {}
                    if browser.operationPresentationID == owner { browser.finishOperationPresentation() }
                }
                do {
                    try await browser.operationCoordinator.prepareOperationState(for: engine)
                    guard maySubmit() else { return }
                    let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                    let plan: ReceivedFilePlan
                    if choice.options.layout.hasAPFS {
                        plan = try await RawDiskImageLayout.prepareNewAPFSVolume(choice.options, named: choice.name, in: folder,
                            observing: selection, including: rows, excluding: roots, using: engine)
                    } else {
                        plan = try await engine.prepareBlankDiskImage(choice.options, named: choice.name, in: folder,
                            observing: selection, including: rows, chosenCloudRoots: roots)
                    }
                    guard maySubmit() else { await engine.discardUnusedReceivedFile(plan); return }
                    let result = await engine.performReceivedFile(plan, progress: browser.operationProgressSink)
                    browser.completeRecoverablePresentation(result, initiatingTab: tab, visit: visit, presentsResult: ownsVisit())
                } catch {
                    if ownsVisit(), !(error is CancellationError) { browser.showOperationError(error) }
                }
            }
        }
    }
}

private func diskImagePartitionSize(_ bytes: UInt64) -> String {
    bytes.isMultiple(of: 1 << 20) ? "\((bytes >> 20).formatted()) MiB" : "\(bytes.formatted()) bytes"
}
