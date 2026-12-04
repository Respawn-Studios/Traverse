#if DEBUG
import AppKit
@_spi(ApplicationOwnership) import DiskImages
import CryptoKit
import Darwin
import Foundation
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) @testable import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

extension OperationAccessRecoveryVerification {
    static func verifyBlankDiskImageCreation(in browser: BrowserViewController, root: URL, mbr: Bool) async throws {
        let image = root.appendingPathComponent("source/Prepared Disk Image.vhd")
        let action = #selector(BrowserViewController.createBlankDiskImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.focusBrowserContent()
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "The native image command did not dispatch")
        try await wait("Cancel New Disk Image") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(!FileManager.default.fileExists(atPath: image.path), "Cancelled creation produced an image")
        browser.operationNamePrompt = nil
        try require(NSApp.sendAction(action, to: browser, from: item), "New Disk Image did not open its native sheet")
        try await wait("Show disk-image choices") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
        guard let sheet = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
        let controls = UIVerification.viewTree(from: sheet)
        guard let layout = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Disk image layout" }),
              let capacity = controls.compactMap({ $0 as? NSComboBox }).first(where: { $0.accessibilityLabel() == "Disk image capacity in MiB" }),
              let name = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Image filename" }),
              let volume = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Volume name" }),
              let apply = layout.action, let create = find("Create Image", in: sheet) else { throw Failure.missingButton }
        try require(!volume.isEnabled && layout.titleOfSelectedItem == "Empty GUID map", "The empty GUID default offered a volume name")
        layout.selectItem(withTitle: "FAT32 (GUID)")
        NSApp.sendAction(apply, to: layout.target, from: layout)
        name.stringValue = image.lastPathComponent
        volume.stringValue = "Invalid/Label"
        volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
        try require(volume.isEnabled && !create.isEnabled, "The FAT32 choices admitted an invalid label")
        volume.stringValue = "Travel 2026"
        volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
        try require(create.isEnabled, "The FAT32 choices refused a valid volume label")
        try require(layout.item(withTitle: "exFAT (GUID)") != nil, "The existing exFAT GUID choice disappeared")
        layout.selectItem(withTitle: "exFAT (MBR)")
        NSApp.sendAction(apply, to: layout.target, from: layout)
        try require(layout.titleOfSelectedItem == "exFAT (MBR)" && volume.isEnabled && create.isEnabled,
            "The exFAT MBR choice did not show a usable volume name")
        try require(layout.item(withTitle: "FAT32 (volume only)") != nil, "The FAT32 volume-only choice did not appear")
        layout.selectItem(withTitle: "exFAT (volume only)")
        NSApp.sendAction(apply, to: layout.target, from: layout)
        try require(layout.titleOfSelectedItem == "exFAT (volume only)" && volume.isEnabled && create.isEnabled,
            "The exFAT volume-only choice did not show a usable volume name")
        try require(layout.item(withTitle: "FAT16 (MBR)") != nil, "The FAT16 MBR choice did not appear")
        layout.selectItem(withTitle: "FAT16 (volume only)")
        NSApp.sendAction(apply, to: layout.target, from: layout)
        try require(layout.titleOfSelectedItem == "FAT16 (volume only)" && volume.isEnabled && create.isEnabled,
            "The FAT16 volume-only choice did not accept the reviewed name")
        layout.selectItem(withTitle: mbr ? "exFAT + FAT32 (MBR)" : "exFAT + FAT32 (GUID)")
        NSApp.sendAction(apply, to: layout.target, from: layout)
        sheet.layoutSubtreeIfNeeded()
        guard let secondaryField = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "FAT32 volume name" }),
              volume.accessibilityLabel() == "exFAT volume name" else { throw Failure.missingButton }
        volume.stringValue = "Dépôt 🧭 東京"
        volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
        secondaryField.stringValue = "Bad/Name"
        secondaryField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: secondaryField))
        try require(!create.isEnabled, "The paired layout admitted an invalid second label")
        secondaryField.stringValue = "Old Gear"
        secondaryField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: secondaryField))
        try require(create.isEnabled, "The paired layout refused its two volume names")
        capacity.stringValue = "127"
        capacity.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: capacity))
        try require(!create.isEnabled, "The paired layout admitted a capacity below its minimum")
        capacity.stringValue = "1024"
        capacity.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: capacity))
        try require(!create.isEnabled, "The VHD layout did not leave room for the footer")
        capacity.stringValue = "129"
        capacity.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: capacity))
        try require(create.isEnabled, "The paired layout refused a valid custom capacity")
        guard let exFATSize = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "exFAT size in MiB" }), !exFATSize.isHiddenOrHasHiddenAncestor,
              let reviewedCapacity = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityIdentifier() == "disk-image-volume-capacities" }),
              let chooser = browser.viewIfLoaded?.window?.attachedSheet else { throw Failure.missingButton }
        try require(reviewedCapacity.stringValue.hasPrefix(mbr ? "exFAT 63 MiB · FAT32 65" : "exFAT 63 MiB · FAT32 64"),
            "The paired sheet did not show the default allocation")
        let firstMiB = mbr ? 65 : 64
        exFATSize.stringValue = String(firstMiB + 1)
        exFATSize.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: exFATSize))
        try require(!create.isEnabled && reviewedCapacity.stringValue.isEmpty, "An invalid split left stale capacity information")
        exFATSize.stringValue = String(firstMiB)
        exFATSize.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: exFATSize))
        try require(create.isEnabled && reviewedCapacity.stringValue.hasPrefix("exFAT \(firstMiB) MiB · FAT32 63"),
            "The paired sheet did not show the adjusted allocation")
        guard let unallocated = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "Unallocated space in MiB" }), !unallocated.isHiddenOrHasHiddenAncestor
        else { throw Failure.missingButton }
        unallocated.stringValue = "2"
        unallocated.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: unallocated))
        try require(!create.isEnabled && reviewedCapacity.stringValue.isEmpty, "The original size accepted an excessive unallocated range")
        capacity.stringValue = "131"
        capacity.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: capacity))
        try require(create.isEnabled && reviewedCapacity.stringValue.contains("2 MiB unallocated"), "The sheet did not include reserved space in its capacity review")
        try await UIVerification.snapshot(chooser, to: root.appendingPathComponent("evidence/custom-disk-image-split.png"))
        create.performClick(nil)
        try await wait("Show the completed blank disk image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.displayedEntries.contains { $0.url == image }
        }
        guard let entry = browser.displayedEntries.first(where: { $0.url == image }) else { throw Failure.invalid }
        let result = try await RawDiskImageLayout.inspect(entry, excluding: [])
        guard result.imageFormat == .fixedVHD, result.fixedVHDIdentifier != nil,
              result.fixedVHDIdentifier != result.diskGUID, result.scheme == (mbr ? .masterBootRecord : .guid),
              result.partitions.count == 2,
              result.byteCount == 131 << 20, entry.byteCount == (131 << 20) + 512,
              let first = result.partitions.first, let second = result.partitions.last,
              let exFAT = first.exFATBootRecord, let fat32 = second.fat32BootRecord else { throw Failure.invalid }
        let split = UInt64(firstMiB + 1) << 20, end = result.byteCount - (2 << 20) - (mbr ? 0 : 33 * 512)
        try require(first.bytes == (1 << 20)..<split && second.bytes == split..<end
            && exFAT.capacity == UInt64(firstMiB) << 20 && fat32.capacity == end - split
            && exFAT.rootMetadata?.volumeLabel?.utf16.elementsEqual("Dépôt 🧭 東京".utf16) == true
            && fat32.volumeLabel == "OLD GEAR" && fat32.allocation?.checkedMirror == true
            && (mbr ? first.guidEntry == nil && second.guidEntry == nil
                : first.guidEntry?.name?.utf16.elementsEqual("Dépôt 🧭 東京".utf16) == true
                    && second.guidEntry?.name == "OLD GEAR" && first.guidEntry?.identity != second.guidEntry?.identity
                    && result.guidUnallocatedRanges?.last == end..<(end + (2 << 20))),
            "The normal operation did not publish both reviewed detached volumes")
        let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
        try require((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
            "The generated image was not owner-only")

        let properties = FilePropertiesWindowController(settings: browser.settings, copyPaths: { _ in })
        guard let window = properties.window else { throw Failure.invalid }
        defer { window.close() }
        properties.update(urls: [image], diskImage: .init(entry: entry, excludedCloudRoots: []))
        window.setFrameOrigin(.init(x: -12_000, y: -12_000))
        window.orderFront(nil)
        func button(_ name: String) -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: window).first { $0.name == name }
        }
        try await wait("Show Check Layout for the generated VHD") { button("Check Layout") != nil }
        try require(button("Check Layout")?.accessibilityPerformPress() == true, "The installed Properties view did not start Check Layout")
        let firstPartition = "Partition 1 · Dépôt 🧭 東京", secondPartition = "Partition 2 · OLD GEAR"
        func selected(_ name: String) -> Bool {
            button(name)?.stringValue == "Selected"
        }
        try await wait("Show both checked partition ranges with the first selected") { selected(firstPartition) && button(secondPartition) != nil }
        try require(button(secondPartition)?.accessibilityPerformPress() == true, "The second partition range was not operable")
        try await wait("Select the second partition in the layout map") { selected(secondPartition) && !selected(firstPartition) }
        let gaps = mbr ? "Unallocated in primary MBR" : "Unallocated in GUID usable area"
        let usableEnd = end + (2 << 20)
        try await wait("Show a disclosure for unallocated disk image ranges") { button(gaps) != nil }
        try require(button(gaps)?.accessibilityPerformPress() == true, "Opening the unallocated ranges failed")
        try await wait("Show the exact tail gap and retain the selected partition") {
            selected(secondPartition) && UIVerification.ownedAccessibilityTexts(in: window).contains {
                $0.contains("Byte \(end.formatted()) to before \(usableEnd.formatted())")
            }
        }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/disk-image-partition-map.png"))
    }

    static func verifyFourKiBImageCreation(in browser: BrowserViewController, root: URL) async throws {
        let output = root.appendingPathComponent("source/Four KiB.img")
        let action = #selector(BrowserViewController.createBlankDiskImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "The New Disk Image action did not open")
        try await wait("Show raw-image options") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
        guard let chooser = browser.viewIfLoaded?.window?.attachedSheet, let sheet = chooser.contentView else { throw Failure.missingButton }
        let controls = UIVerification.viewTree(from: sheet)
        guard let layout = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Disk image layout" }),
              let sector = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Logical sector size" }),
              let capacity = controls.compactMap({ $0 as? NSComboBox }).first(where: { $0.accessibilityLabel() == "Disk image capacity in MiB" }),
              let name = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Image filename" }),
              let volume = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Volume name" }),
              let gap = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Unallocated space in MiB" }),
              let review = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "disk-image-volume-capacities" }),
              let create = find("Create Image", in: sheet), let selectLayout = layout.action, let selectSector = sector.action
        else { throw Failure.missingButton }
        try require(sector.titleOfSelectedItem == "512 bytes" && !sector.isHiddenOrHasHiddenAncestor,
            "The default empty GUID image did not show its 512-byte geometry")
        layout.selectItem(withTitle: "FAT32 (GUID)")
        NSApp.sendAction(selectLayout, to: layout.target, from: layout)
        try require(sector.isHiddenOrHasHiddenAncestor, "FAT32 offered unqualified 4 KiB sector geometry")
        layout.selectItem(withTitle: "ext4 (GUID)")
        NSApp.sendAction(selectLayout, to: layout.target, from: layout)
        sector.selectItem(withTitle: "4 KiB")
        NSApp.sendAction(selectSector, to: sector.target, from: sector)
        func set(_ field: NSTextField, to value: String) {
            field.stringValue = value
            field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        }
        set(name, to: "Four KiB.vhd")
        try require(!create.isEnabled, "A 4 KiB image accepted a fixed-VHD envelope")
        set(name, to: output.lastPathComponent)
        set(capacity, to: "65")
        try require(!create.isEnabled, "A 4 KiB volume could not reach its reported minimum")
        set(capacity, to: "160")
        set(volume, to: "Four KiB Data")
        set(gap, to: "32")
        try require(create.isEnabled && review.stringValue.contains("126 MiB") && review.stringValue.contains("4 KiB logical sectors"),
            "The sheet did not confirm its raw sector size and actual allocated capacity")
        try await UIVerification.snapshot(chooser, to: root.appendingPathComponent("evidence/disk-image-four-kiB-creation.png"))
        create.performClick(nil)
        try await wait("Publish the new raw 4 KiB image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.displayedEntries.contains { $0.url == output }
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let image = try await RawDiskImageLayout.inspect(row, excluding: [])
        let editable = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: [])
        try require(image.imageFormat == .raw && image.scheme == .guid && image.logicalSectorBytes == 4_096
            && image.byteCount == 160 << 20 && editable.partitions.count == 1
            && editable.partitions.first?.bytes == (1 << 20)..<(127 << 20)
            && editable.partitions.first?.ext4Superblock?.volumeLabel == "Four KiB Data",
            "The published image did not match its layout or subsequent partition tools")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let result = await cold.undo(recordID: record)
        try require(result.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the created 4 KiB image")
    }

    static func verifyDetachedNTFSCopy(in browser: BrowserViewController, root: URL) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let input = directory.appendingPathComponent("Original.img"), output = directory.appendingPathComponent("NTFS Partition 1.img")
        try DriveStorageStatusVerification.writeGeneratedNTFSImage(to: input, partitioned: true)
        let before = try Data(contentsOf: input)
        browser.loadLocation()
        try await wait("List the detached NTFS image") { !browser.isLoading && browser.rowsByURL[input] != nil }
        let action = #selector(BrowserViewController.copyPartitionToImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [input])
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command), "Offer the checked NTFS partition")
        try await wait("Review the standalone NTFS copy") { find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let publish = find("Create", in: review)
        else { throw Failure.missingButton }
        try require(UIVerification.viewTree(from: review).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.contains("NTFS") && $0.stringValue.contains("boot offsets") }, "Explain the standalone NTFS adjustment")
        publish.performClick(nil)
        try await wait("Publish the NTFS copy") {
            !browser.isLoading && browser.operationTask == nil && browser.operationPreparationTask == nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let id = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let checked = try await RawDiskImageLayout.inspect(row, excluding: [])
        let readback = try Data(contentsOf: output)
        var expected = before.subdata(in: (1 << 20)..<before.count)
        expected.resetBytes(in: 28..<32)
        let backup = expected.count - 512
        expected.resetBytes(in: (backup + 28)..<(backup + 32))
        try require(checked.scheme == .volumeOnly && checked.partitions.first?.kind == .ntfs
            && checked.partitions.first?.ntfsBootRecord?.volumeMetadata?.label == "Generated NTFS"
            && checked.partitions.first?.ntfsBootRecord?.volumeMetadata?.markedDirty == false
            && readback == expected, "Preserve the NTFS bytes outside the two checked fields")
        let undone = await RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")).undo(recordID: id)
        let retained = try Data(contentsOf: input)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && retained == before, "Cold Undo preserves the input NTFS image")
    }

    static func verifyDetachedPartitionCopy(in browser: BrowserViewController, root: URL, fat32: Bool, qcow2: Bool,
                                                     mbr: Bool) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("partition-fixture-history"))
        let selection = try await fixture.observeSelection([directory], preventingMaterialization: true)
        guard let size = BlankDiskImageOptions.Size(rawValue: fat32 ? 259 : 64), let engine = browser.recoverableFileOperations
        else { throw Failure.invalid }
        let name = fat32 ? "FAT32" : "ext4"
        let fixtureLayout: BlankDiskImageOptions.Layout = mbr ? .mbrExt4 : (fat32 ? .guidFAT32 : .guidExt4)
        let plan = try await fixture.prepareBlankDiskImage(.init(layout: fixtureLayout, size: size,
            volumeLabel: "Extract", logicalSectorSize: fat32 ? .fourKiB : .bytes512),
            named: "Full Disk.img", in: directory, observing: selection, chosenCloudRoots: [])
        let created = await fixture.performReceivedFile(plan)
        try require(created.result.disposition == .succeeded, "Create a generated \(mbr ? "primary MBR" : "GPT") \(name) image")
        let raw = plan.destination
        browser.loadLocation()
        try await wait("List the generated image") { !browser.isLoading && browser.rowsByURL[raw] != nil }
        guard let rawRow = browser.displayedEntries.first(where: { $0.url == raw }) else { throw Failure.invalid }
        let layout = try await RawDiskImageLayout.inspect(rawRow, excluding: [])
        guard layout.scheme == (mbr ? .masterBootRecord : .guid), let part = layout.copyablePartitions.first,
              fat32 ? part.fat32BootRecord != nil : part.ext4Superblock != nil
        else { throw Failure.invalid }
        let source: URL
        if qcow2 {
            let conversion = try await QCOW2Conversion.inspect(rawRow, excluding: [])
            let wrapped = try await conversion.prepareCopy(of: rawRow, named: "Full Disk.qcow2",
                observing: fixture.observeSelection([directory, raw], preventingMaterialization: true), excluding: [], using: fixture)
            try require(await fixture.performReceivedFile(wrapped).result.disposition == .succeeded, "Build the mapped fixture")
            source = wrapped.destination
            browser.loadLocation()
            try await wait("List the generated QCOW2 image") { !browser.isLoading && browser.rowsByURL[source] != nil }
        } else { source = raw }
        let expected = try await Task.detached {
            let bytes = try Data(contentsOf: raw, options: .mappedIfSafe)
            let range = Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound)
            var volume = SHA256()
            if fat32 {
                let end = range.lowerBound + 7 * 4_096
                var boot = Data(bytes[range.lowerBound..<end])
                boot.resetBytes(in: 28..<32)
                boot.resetBytes(in: (6 * 4_096 + 28)..<(6 * 4_096 + 32))
                volume.update(data: boot)
                volume.update(data: bytes[end..<range.upperBound])
            } else { volume.update(data: bytes[range]) }
            let disk = try qcow2 ? SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) : SHA256.hash(data: bytes)
            return (disk: disk, volume: volume.finalize())
        }.value
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        let action = #selector(BrowserViewController.copyPartitionToImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "Open the regular-file partition copy")
        try await wait("Show the checked partition copy review") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
        guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "Full name, including extension" }),
              let button = find("Create", in: view) else { throw Failure.missingButton }
        try require(field.stringValue == "\(name) Partition 1.img" && button.isEnabled, "Name the exact checked \(name) partition")
        let output = directory.appendingPathComponent(field.stringValue)
        button.performClick(nil)
        try await wait("Publish an exact standalone volume") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let bare = try await RawDiskImageLayout.inspect(row, excluding: [])
        let matches = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == expected.volume
                && SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == expected.disk
        }.value
        try require(matches && bare.scheme == .volumeOnly && bare.partitions.first?.ext4Superblock == part.ext4Superblock
            && bare.partitions.first?.fat32BootRecord == part.fat32BootRecord && (!fat32 || bare.logicalSectorBytes == 4_096),
            "The copied volume or source differed from the reviewed range")
        let undone = await engine.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && FileManager.default.fileExists(atPath: source.path)
            && !FileManager.default.fileExists(atPath: output.path), "Undo did not settle the standalone copy")
    }

    static func verifyFATVolumeResize(in browser: BrowserViewController, root: URL, growing: Bool, fat16: Bool) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let input = directory.appendingPathComponent("PRESERVE.TXT")
        let format = fat16 ? "FAT16" : "FAT32"
        let sourceSize = fat16 ? 64 : 260
        let currentSize = fat16 && growing ? 32 : sourceSize
        let data = Data("Checked \(format) resize keeps this generated file.\n".utf8)
        try data.write(to: input, options: .withoutOverwriting)
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("fat-resize-fixture"))
        let selection = try await fixture.observeSelection([directory, input], preventingMaterialization: true)
        let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let inputRow = rows.first(where: { $0.url == input }), let size = BlankDiskImageOptions.Size(rawValue: sourceSize) else {
            throw Failure.invalid
        }
        let original = try await fixture.prepareBlankDiskImage(.init(layout: fat16 ? .volumeFAT16 : .volumeFAT32,
            size: size, volumeLabel: "CHECKED", logicalSectorSize: fat16 ? .bytes512 : .fourKiB),
            named: "Original Volume.img", in: directory, observing: selection,
            including: [inputRow], chosenCloudRoots: [])
        let result = await fixture.performReceivedFile(original)
        try require(result.result.disposition == .succeeded, "Create the populated \(format) volume")
        let source: URL
        if fat16 && growing {
            let listed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = listed.first(where: { $0.url == original.destination }) else { throw Failure.invalid }
            let scope = try await fixture.observeSelection([directory, row.url], preventingMaterialization: true)
            let reduction = try await RawDiskImageLayout.inspectFATVolumeResize(row, direction: .shrink, excluding: [])
            let compact = try await reduction.prepareCopy(of: row, sizeMiB: currentSize, named: "Compact Volume.img",
                observing: scope, excluding: [], using: fixture)
            let published = await fixture.performReceivedFile(compact)
            try require(published.result.disposition == .succeeded, "Prepare a smaller FAT16 source with unused table entries")
            source = compact.destination
        } else { source = original.destination }
        let initial = try await Task.detached { try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the generated standalone \(format) volume") { !browser.isLoading && browser.rowsByURL[source] != nil }
        let action = growing ? #selector(BrowserViewController.growFATVolumeToNewFile(_:))
            : #selector(BrowserViewController.shrinkFATVolumeToNewFile(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Review a separate \(format) volume")
        try await wait("Show the checked size range") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
        }
        guard let sizeView = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: sizeView).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "New image size (MiB)" }),
              let advance = find("Continue", in: sizeView) else { throw Failure.missingButton }
        try require(field.stringValue == String(currentSize + (growing ? 1 : -1)), "Offer the nearest checked whole-MiB capacity")
        let requested = fat16 ? (growing ? 48 : 32) : (growing ? 288 : 257)
        field.stringValue = String(requested)
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try require(advance.isEnabled, "Admit a \(format) cluster count that stays in range")
        advance.performClick(nil)
        try await wait("Show the separate image name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let create = find("Create", in: review) else {
            throw Failure.missingButton
        }
        create.performClick(nil)
        let output = directory.appendingPathComponent((growing ? "Larger " : "Smaller ") + format + " Volume.img")
        try await wait("Save the verified \(format) volume copy") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let copied = browser.displayedEntries.first(where: { $0.url == output }) else { throw Failure.invalid }
        let checked = try await RawDiskImageLayout.inspect(copied, excluding: [])
        let unchanged = try await Task.detached {
            let original = try Data(contentsOf: source, options: .mappedIfSafe)
            guard SHA256.hash(data: original) == initial else { return false }
            if !fat16 { return true }
            let changed = try Data(contentsOf: output, options: .mappedIfSafe)
            let preserved = min(original.count, changed.count)
            return changed.prefix(32) == original.prefix(32) && changed[36..<preserved] == original[36..<preserved]
                && changed.dropFirst(preserved).allSatisfy { $0 == 0 }
        }.value
        let record = fat16 ? checked.partitions.first?.fat16BootRecord : checked.partitions.first?.fat32BootRecord
        try require(unchanged && checked.scheme == .volumeOnly && checked.byteCount == UInt64(requested << 20)
            && checked.logicalSectorBytes == (fat16 ? 512 : 4_096) && record?.volumeLabel == "CHECKED"
            && record?.allocation?.checkedMirror == true,
            "Verify the standalone geometry and original image")
        if fat16 {
            guard let recordID = browser.lastRecoveryRecordID, let engine = browser.recoverableFileOperations else { throw Failure.invalid }
            let undo = await engine.undo(recordID: recordID)
            try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
                && FileManager.default.fileExists(atPath: source.path), "Undo only the new FAT16 image")
        }
    }

    static func verifyExt4VolumeResize(in browser: BrowserViewController, root: URL) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let member = directory.appendingPathComponent("Keep.txt")
        let bytes = Data("Preserve these ext4 bytes and their block address.\n".utf8)
        try bytes.write(to: member, options: .withoutOverwriting)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let row = rows.first(where: { $0.url == member }),
              let size = BlankDiskImageOptions.Size(rawValue: BlankDiskImageOptions.Size.minimumMiB) else { throw Failure.invalid }
        let scope = try await engine.observeSelection([directory, member], preventingMaterialization: true)
        let options = BlankDiskImageOptions(layout: .volumeExt4, size: size, volumeLabel: "Checked ext4", trailingUnallocatedMiB: 0)
        let create = try await engine.prepareBlankDiskImage(options, named: "Original.img", in: directory,
            observing: scope, including: [row], chosenCloudRoots: [])
        let original = create.destination
        let authored = await engine.performReceivedFile(create)
        try require(authored.result.disposition == .succeeded, "Author a standalone ext4 volume")
        let digest = try await Task.detached { try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the generated ext4 volume") { !browser.isLoading && browser.rowsByURL[original] != nil }
        let action = #selector(BrowserViewController.resizeExt4VolumeToNewFile(_:))
        for requested in [16, 80] {
            browser.focusBrowserContent()
            browser.renderFilePresentation(selection: [original])
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
                throw Failure.missingButton
            }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open ext4 resize review")
            try await wait("Show the checked ext4 size range") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
                  let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "New image size (MiB)" }), let advance = find("Continue", in: view)
            else { throw Failure.missingButton }
            field.stringValue = String(size.rawValue)
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            try require(!advance.isEnabled, "Refuse an unchanged size")
            field.stringValue = String(requested)
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            try require(advance.isEnabled, "Allow the checked size in the same block group")
            advance.performClick(nil)
            try await wait("Review the separate ext4 copy") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
            }
            guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let accept = find("Create", in: review)
            else { throw Failure.missingButton }
            accept.performClick(nil)
            let output = directory.appendingPathComponent("Resized ext4 Volume.img")
            try await wait("Publish the checked ext4 copy") {
                browser.operationTask == nil && browser.operationPreparationTask == nil && !browser.isLoading
                    && browser.rowsByURL[output] != nil && browser.lastRecoveryRecordID != nil
            }
            guard let current = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
            else { throw Failure.invalid }
            let layout = try await RawDiskImageLayout.inspect(current, excluding: [])
            let matches = try await Task.detached {
                let data = try Data(contentsOf: output, options: .mappedIfSafe)
                let source = try Data(contentsOf: original, options: .mappedIfSafe)
                return SHA256.hash(data: source) == digest && data.range(of: bytes) == source.range(of: bytes)
            }.value
            try require(matches && layout.scheme == .volumeOnly && layout.byteCount == UInt64(requested) << 20
                && layout.partitions.first?.ext4Superblock?.volumeLabel == "Checked ext4", "Check allocation and exact source preservation")
            let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
            let undone = await cold.undo(recordID: record)
            try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
                "Cold Undo removed only the resized copy")
            browser.loadLocation()
            try await wait("Refresh after cold Undo") { !browser.isLoading && browser.rowsByURL[output] == nil }
        }
    }

    static func verifyExFATVolumeResize(in browser: BrowserViewController, root: URL, fourKiB: Bool, growing: Bool = false) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let member = directory.appendingPathComponent("Keep This.txt")
        let body = Data((growing ? "A checked exFAT growth keeps these generated bytes.\n"
            : "A checked exFAT shrink keeps these generated bytes.\n").utf8)
        try body.write(to: member, options: .withoutOverwriting)
        let author = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("exfat-resize-fixture"))
        let selection = try await author.observeSelection([directory, member], preventingMaterialization: true)
        let files = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let input = files.first(where: { $0.url == member }), let capacity = BlankDiskImageOptions.Size(rawValue: 128)
        else { throw Failure.invalid }
        let generated = try await author.prepareBlankDiskImage(.init(layout: .volumeExFAT, size: capacity, volumeLabel: "Checked",
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512), named: "Original Volume.img", in: directory, observing: selection,
            including: [input], chosenCloudRoots: [])
        let created = await author.performReceivedFile(generated)
        try require(created.result.disposition == .succeeded, "Create the populated standalone exFAT volume")
        let source = generated.destination
        let changed = directory.appendingPathComponent(growing ? "Nonzero Alignment Padding.img" : "Nonzero Tail.img")
        let requested = growing ? 256 : 96
        let direction: RawDiskImageLayout.ExFATVolumeResize.Direction = growing ? .grow : .shrink
        let sector = fourKiB ? 4_096 : 512
        let digest = try await Task.detached {
            try FileManager.default.copyItem(at: source, to: changed)
            let tail = try FileHandle(forWritingTo: changed)
            defer { try? tail.close() }
            try tail.seek(toOffset: growing ? UInt64(24 * sector) : 120 << 20)
            try tail.write(contentsOf: Data("Generated nonzero padding".utf8))
            return try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        }.value
        browser.loadLocation()
        try await wait("List both generated exFAT images") { !browser.isLoading && browser.rowsByURL[source] != nil && browser.rowsByURL[changed] != nil }
        guard let changedRow = browser.displayedEntries.first(where: { $0.url == changed }),
              let originalRow = browser.displayedEntries.first(where: { $0.url == source }) else { throw Failure.invalid }
        let originalLayout = try await RawDiskImageLayout.inspect(originalRow, excluding: [])
        let refusedName = "Padding Was Not Copied.img"
        let checked = try await RawDiskImageLayout.inspectExFATVolumeResize(changedRow, direction: direction, excluding: [])
        try require(checked.fileCount == 1 && checked.sizesMiB.contains(requested), "The test padding does not change the allocation map")
        let scope = try await author.observeSelection([directory, changed], preventingMaterialization: true)
        do {
            _ = try await checked.prepareCopy(of: changedRow, sizeMiB: requested, named: refusedName, observing: scope, excluding: [], using: author)
            throw Failure.invalid
        } catch FileOperationFailure.sourceChanged {}
        try require(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(refusedName).path), "Nonzero padding offered a copy")

        let action = growing ? #selector(BrowserViewController.growExFATVolumeToNewFile(_:))
            : #selector(BrowserViewController.shrinkExFATVolumeToNewFile(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        try require(browser.validateMenuItem(menu) && NSApp.sendAction(action, to: browser, from: menu), "Review a separate exFAT volume")
        try await wait("Show the checked size range") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
        }
        guard let sizeView = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: sizeView).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "New image size (MiB)" }), let advance = find("Continue", in: sizeView)
        else { throw Failure.missingButton }
        field.stringValue = String(requested)
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try require(advance.isEnabled, "Admit a size retaining the allocation bitmap")
        advance.performClick(nil)
        try await wait("Show the separate image name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let create = find("Create", in: review) else {
            throw Failure.missingButton
        }
        create.performClick(nil)
        let output = directory.appendingPathComponent(growing ? "Larger exFAT Volume.img" : "Smaller exFAT Volume.img")
        try await wait("Save the verified exFAT copy") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let layout = try await RawDiskImageLayout.inspect(row, excluding: [])
        let matches = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest
                && Data(contentsOf: output, options: .mappedIfSafe).range(of: body) != nil
        }.value
        guard let old = originalLayout.partitions.first?.exFATBootRecord?.rootMetadata,
              let resized = layout.partitions.first?.exFATBootRecord?.rootMetadata else { throw Failure.invalid }
        try require(matches && layout.scheme == .volumeOnly && layout.byteCount == UInt64(requested) << 20
            && layout.logicalSectorBytes == sector && resized.volumeLabel == "Checked"
            && (growing ? resized.allocatedClusters == old.allocatedClusters + 1 && resized.freeBytes > old.freeBytes
                        : resized.allocatedClusters == old.allocatedClusters && resized.freeBytes < old.freeBytes),
            "The separate output lost its files, geometry or checked allocation")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && FileManager.default.fileExists(atPath: source.path), "Cold Undo did not settle just the resized copy")
    }

    enum PartitionResizeWrapper: String, Sendable { case vhd, qcow2, dmg }

    static func verifyPartitionResize(in browser: BrowserViewController, root: URL, fourKiB: Bool, growing: Bool,
        format: RawDiskImageLayout.PartitionResize.Format = .exFAT, primaryMBR: Bool = false,
        wrapper: PartitionResizeWrapper? = nil) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let fat16 = format == .fat16
        let fat32 = format == .fat32
        let ext4 = format == .ext4
        let filesystem = switch format { case .fat16: "FAT16"; case .fat32: "FAT32"; case .exFAT: "exFAT"; case .ext4: "ext4" }
        let member = directory.appendingPathComponent(fat16 || fat32 ? "KEEP.TXT" : "Retained.txt")
        let body = Data("A generated \(filesystem) partition keeps this file.\n".utf8)
        try body.write(to: member, options: .withoutOverwriting)
        let author = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("partition-resize-fixture"))
        let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let observed = try await author.observeSelection([directory, member], preventingMaterialization: true)
        let imageMiB = wrapper == .dmg || fat16 ? 128 : ext4 ? 160 : fat32 ? (fourKiB ? 400 : primaryMBR ? 192 : 128) : (fourKiB ? 256 : 464)
        let reserved = wrapper == .dmg ? 48 : fat16 ? 32 : ext4 ? 92 : fat32 ? (fourKiB ? 100 : 48) : (growing ? 128 : 64)
        guard let file = entries.first(where: { $0.url == member }),
              let size = BlankDiskImageOptions.Size(rawValue: imageMiB) else { throw Failure.invalid }
        let seedLayout: BlankDiskImageOptions.Layout = if fat16 { primaryMBR ? .fat16 : .guidFAT16 }
        else if ext4 { primaryMBR ? .mbrExt4 : .guidExt4 }
        else if primaryMBR {
            fat32 || !growing ? .mbrExFATAndFAT32 : .mbrExFAT
        } else { fat32 ? .guidFAT32 : (fourKiB || wrapper == .dmg ? .guidExFAT : .guidEFIAndExFAT) }
        let seed = try await author.prepareBlankDiskImage(.init(layout: seedLayout,
            size: size, volumeLabel: "Checked", includedFilesVolume: fat16 ? .fat16 : ext4 ? .ext4 : fat32 ? .fat32 : .exFAT,
            trailingUnallocatedMiB: reserved,
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512), named: "Original Partition Image.img", in: directory,
            observing: observed, including: [file], chosenCloudRoots: [])
        let created = await author.performReceivedFile(seed)
        try require(created.result.disposition == .succeeded, "Create the original partitioned volume")
        let rawOriginal: URL
        if fat16 && growing {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = rows.first(where: { $0.url == seed.destination }) else { throw Failure.invalid }
            let smaller = try await RawDiskImageLayout.inspectFATPartitionResize(row, direction: .shrink, excluding: [])
            guard let choice = smaller.choices.first, choice.sizesMiB.contains(48) else { throw Failure.invalid }
            let plan = try await smaller.prepareCopy(of: row, partition: choice.partition.id, sizeMiB: 48,
                named: "FAT16 with Table Space.img", observing: author.observeSelection([directory, seed.destination],
                preventingMaterialization: true), excluding: [], using: author)
            try require(await author.performReceivedFile(plan).result.disposition == .succeeded, "Prepare a FAT16 volume with reusable table space")
            rawOriginal = plan.destination
        } else { rawOriginal = seed.destination }
        let initialRows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let listed = initialRows.first(where: { $0.url == rawOriginal }) else { throw Failure.invalid }
        let layout = try await RawDiskImageLayout.inspect(listed, excluding: [])
        let expectedScheme: RawDiskImageLayout.Scheme = primaryMBR ? .masterBootRecord : .guid
        let direction: RawDiskImageLayout.ExFATVolumeResize.Direction = growing ? .grow : .shrink
        let offer = try await RawDiskImageLayout.inspectPartitionResize(listed, format: format, direction: direction, excluding: [])
        func freeBytes(_ partition: RawDiskImageLayout.Partition) -> UInt64? {
            let fat = partition.fat16BootRecord?.allocation?.freeBytes ?? partition.fat32BootRecord?.allocation?.freeBytes
            return fat ?? partition.exFATBootRecord?.rootMetadata?.freeBytes ?? partition.ext4Superblock?.reportedFreeBytes
        }
        guard offer.scheme == expectedScheme, offer.choices.count == 1, let choice = offer.choices.first,
              let priorFree = freeBytes(choice.partition)
        else { throw Failure.invalid }
        let partition = choice.partition
        let requested = growing ? min(choice.sizesMiB.lowerBound + 120, choice.sizesMiB.upperBound - 2)
            : (choice.sizesMiB.lowerBound + choice.sizesMiB.upperBound) / 2
        let end = partition.bytes.lowerBound + (UInt64(requested) << 20)
        let rawChanged = directory.appendingPathComponent("Occupied Gap Image.img")
        let fullBytes = layout.byteCount
        let digest = try await Task.detached {
            try FileManager.default.copyItem(at: rawOriginal, to: rawChanged)
            let handle = try FileHandle(forWritingTo: rawChanged)
            defer { try? handle.close() }
            try handle.seek(toOffset: min(partition.bytes.upperBound, end) + 1_024)
            try handle.write(contentsOf: Data("Unallocated is not necessarily vacant".utf8))
            return SHA256.hash(data: try Data(contentsOf: rawOriginal, options: .mappedIfSafe))
        }.value
        func wrapped(_ raw: URL, as wrapper: PartitionResizeWrapper, named base: String) async throws -> URL {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let source = rows.first(where: { $0.url == raw }) else { throw Failure.invalid }
            let chosen = try await author.observeSelection([directory, raw], preventingMaterialization: true)
            let name = base + "." + wrapper.rawValue
            let plan: ReceivedFilePlan
            switch wrapper {
            case .vhd:
                let converter = try await RawDiskImageLayout.inspectFixedVHDConversion(source, excluding: [])
                plan = try await converter.prepareCopy(of: source, named: name, observing: chosen, excluding: [], using: author)
            case .qcow2:
                let converter = try await QCOW2Conversion.inspect(source, excluding: [])
                plan = try await converter.prepareCopy(of: source, named: name, observing: chosen, excluding: [], using: author)
            case .dmg:
                let converter = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(source, excluding: [])
                plan = try await converter.prepareCopy(of: source, named: name, observing: chosen, excluding: [], using: author)
            }
            try require(await author.performReceivedFile(plan).result.disposition == .succeeded, "Prepare the mapped resize fixture")
            return plan.destination
        }
        let original = if let wrapper { try await wrapped(rawOriginal, as: wrapper, named: "Original Partition Image") } else { rawOriginal }
        let changed = if let wrapper { try await wrapped(rawChanged, as: wrapper, named: "Occupied Gap Image") } else { rawChanged }
        let wrappedDigest = wrapper != nil ? try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe))
        }.value : nil
        browser.loadLocation()
        try await wait("List the generated disk images") {
            !browser.isLoading && browser.rowsByURL[original] != nil && browser.rowsByURL[changed] != nil
        }
        guard let changedRow = browser.displayedEntries.first(where: { $0.url == changed }) else { throw Failure.invalid }
        let refused = try await RawDiskImageLayout.inspectPartitionResize(changedRow, format: format, direction: direction, excluding: [])
        let changedSelection = try await author.observeSelection([directory, changed], preventingMaterialization: true)
        let refusedName = wrapper == .vhd ? "Occupied Gap Copy.vhd" : "Occupied Gap Copy.img"
        do {
            _ = try await refused.prepareCopy(of: changedRow, partition: partition.id, sizeMiB: requested, named: refusedName,
                observing: changedSelection, excluding: [], using: author)
            throw Failure.invalid
        } catch FileOperationFailure.sourceChanged {}
        try require(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(refusedName).path),
            "The area used or released by the resize must be zero")
        if primaryMBR && growing && wrapper == nil {
            try await Task.detached {
                let handle = try FileHandle(forWritingTo: changed)
                defer { try? handle.close() }
                try handle.seek(toOffset: 446 + UInt64(partition.id - 1) * 16)
                try handle.write(contentsOf: Data([0x80]))
            }.value
            let refreshed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let changed = refreshed.first(where: { $0.url == changed }) else { throw Failure.invalid }
            do {
                _ = try await RawDiskImageLayout.inspectPartitionResize(changed, format: format, direction: direction, excluding: [])
                throw Failure.invalid
            } catch RawDiskImageLayout.Failure.unsupported {}
        }

        let action: Selector = switch (format, growing) {
        case (.fat16, false), (.fat32, false): #selector(BrowserViewController.shrinkFATPartitionToNewFile(_:))
        case (.fat16, true), (.fat32, true): #selector(BrowserViewController.growFATPartitionToNewFile(_:))
        case (.exFAT, true): #selector(BrowserViewController.growExFATPartitionToNewFile(_:))
        case (.exFAT, false): #selector(BrowserViewController.shrinkExFATPartitionToNewFile(_:))
        case (.ext4, true): #selector(BrowserViewController.growExt4PartitionToNewFile(_:))
        case (.ext4, false): #selector(BrowserViewController.shrinkExt4PartitionToNewFile(_:))
        }
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser))
        else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [original])
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command), "Open the checked partition choice")
        try await wait("Show the partition selector and size") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
        }
        guard let sizeView = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: sizeView).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "New partition size (MiB)" }),
              let popup = UIVerification.viewTree(from: sizeView).compactMap({ $0 as? NSPopUpButton }).first,
              let next = find("Continue", in: sizeView) else { throw Failure.missingButton }
        try require(popup.numberOfItems == 1 && popup.titleOfSelectedItem?.contains("Partition \(partition.id)") == true,
            "Only the eligible partition is selectable")
        func enter(_ count: Int) {
            field.stringValue = String(count)
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        enter(choice.sizesMiB.upperBound + 1)
        try require(!next.isEnabled, "Refuse a size outside the checked extent")
        enter(requested)
        try require(next.isEnabled, "Admit the supported new partition size")
        next.performClick(nil)
        try await wait("Show the separate output name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let create = find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) else { throw Failure.missingButton }
        create.performClick(nil)
        let output = directory.appendingPathComponent((growing ? "Grown " : "Shrunk ") + filesystem
            + " Partition Image" + (wrapper == .vhd ? ".vhd" : ".img"))
        try await wait("Publish the separate resized partitioned image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let after = try await RawDiskImageLayout.inspect(row, excluding: [])
        guard let grown = after.partitions.first(where: { $0.id == partition.id }),
              let resizedFree = freeBytes(grown)
        else { throw Failure.invalid }
        let sector = fourKiB ? 4_096 : 512
        let unchanged = try await Task.detached {
            let before = try Data(contentsOf: rawOriginal, options: .mappedIfSafe)
            let saved = try Data(contentsOf: output, options: .mappedIfSafe)
            let bodyRegion = Int(grown.bytes.lowerBound)..<Int(grown.bytes.upperBound)
            let first = (primaryMBR ? 512 : 2 * sector + 16_384)..<Int(partition.bytes.lowerBound)
            let last = Int(end)..<(Int(fullBytes) - (primaryMBR ? 0 : sector + 16_384))
            if let wrappedDigest {
                let input = try Data(contentsOf: original, options: .mappedIfSafe)
                guard SHA256.hash(data: input) == wrappedDigest else { return false }
                if wrapper == .vhd {
                    guard saved.count == before.count + 512, saved.suffix(512).elementsEqual(input.suffix(512)) else { return false }
                }
            }
            return SHA256.hash(data: before) == digest && saved[first] == before[first] && saved[last] == before[last]
                && saved.range(of: body, in: bodyRegion) != nil
                && (!(ext4 || fat16) || saved.range(of: body, in: bodyRegion) == before.range(of: body, in: bodyRegion))
        }.value
        let released = growing || !after.partitions.contains { $0.bytes.overlaps(end..<partition.bytes.upperBound) }
        try require(unchanged && after.scheme == expectedScheme && after.byteCount == fullBytes
            && after.diskGUID == layout.diskGUID && after.logicalSectorBytes == sector
            && grown.bytes == partition.bytes.lowerBound..<end && grown.guidEntry == partition.guidEntry
            && grown.fat16BootRecord?.volumeLabel == partition.fat16BootRecord?.volumeLabel
            && grown.fat32BootRecord?.volumeLabel == partition.fat32BootRecord?.volumeLabel
            && grown.exFATBootRecord?.rootMetadata?.volumeLabel == partition.exFATBootRecord?.rootMetadata?.volumeLabel
            && grown.ext4Superblock?.uuid == partition.ext4Superblock?.uuid && grown.ext4Superblock?.volumeLabel == partition.ext4Superblock?.volumeLabel
            && (growing ? resizedFree > priorFree : resizedFree < priorFree)
            && released
            && after.partitions.filter({ $0.id != grown.id }) == layout.partitions.filter({ $0.id != partition.id }),
            "Preserve the original, partition identities, file and all out-of-extent bytes")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && FileManager.default.fileExists(atPath: original.path), "Cold Undo must remove just the new image")
    }

    static func verifyVHDXRawCopy(in browser: BrowserViewController, root: URL) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let source = directory.appendingPathComponent("Generated dynamic.vhdx")
        let fixed = directory.appendingPathComponent("Generated conversion-fixed.vhdx")
        let invalid = directory.appendingPathComponent("Generated aliased.vhdx")
        let output = directory.appendingPathComponent("Raw VHDX Copy.img")
        let digest = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        }.value
        try await wait("List the generated VHDX inputs") {
            !browser.isLoading && browser.rowsByURL[source] != nil && browser.rowsByURL[fixed] != nil && browser.rowsByURL[invalid] != nil
        }
        guard let invalidRow = browser.displayedEntries.first(where: { $0.url == invalid }),
              let fixedRow = browser.displayedEntries.first(where: { $0.url == fixed }),
              let engine = browser.recoverableFileOperations else { throw Failure.invalid }
        do {
            _ = try await VHDXDiskImage.inspectRawCopy(invalidRow, excluding: [])
            throw Failure.invalid
        } catch VHDXDiskImage.Failure.invalidMetadata {}
        let invalidMetadata = try await VHDXDiskImage.inspect(invalidRow, excluding: [])
        do {
            _ = try await invalidMetadata.inspectGuestLayout(invalidRow, excluding: [])
            throw Failure.invalid
        } catch VHDXDiskImage.Failure.invalidMetadata {}
        let fixedCopy = try await VHDXDiskImage.inspectRawCopy(fixedRow, excluding: [])
        try require(fixedCopy.metadata.allocation == .fixed, "Read the same bounded blocks from a fixed VHDX")
        let observed = try await engine.observeSelection([directory, fixed], preventingMaterialization: true)
        let fixedPlan = try await fixedCopy.prepareCopy(of: fixedRow, named: "Fixed VHDX Copy.img", observing: observed,
            excluding: [], using: engine)
        let fixedResult = await engine.performReceivedFile(fixedPlan)
        guard fixedResult.result.disposition == .succeeded, let fixedJob = fixedResult.recordID else { throw Failure.invalid }
        let action = #selector(BrowserViewController.convertVHDXToRawImage(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        try require(browser.validateMenuItem(menu) && NSApp.sendAction(action, to: browser, from: menu), "Review a separate raw VHDX copy")
        try await wait("Show the separate VHDX image name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let create = find("Create", in: review) else { throw Failure.missingButton }
        create.performClick(nil)
        try await wait("Save the verified dynamic VHDX copy") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        let matching = try await Task.detached {
            var expected = Data(count: 8 << 20)
            for index in [0, 3, 6] {
                let sample = Data("Traverse generated VHDX virtual block \(index)\n".utf8)
                let start = (index << 20) + 8_192
                expected.replaceSubrange(start..<start + sample.count, with: sample)
            }
            return try Data(contentsOf: output, options: .mappedIfSafe) == expected
                && Data(contentsOf: fixedPlan.destination, options: .mappedIfSafe) == expected
                && SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest
        }.value
        guard matching, let record = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: record)
        let undoneFixed = await cold.undo(recordID: fixedJob)
        try require(undone.result.disposition == .succeeded && undoneFixed.result.disposition == .succeeded
            && !FileManager.default.fileExists(atPath: output.path) && !FileManager.default.fileExists(atPath: fixedPlan.destination.path)
            && FileManager.default.fileExists(atPath: source.path) && FileManager.default.fileExists(atPath: fixed.path),
            "Cold Undo did not settle only the converted copies")
    }

    static func verifyVHDXFixedCopy(in browser: BrowserViewController, root: URL, fourKiB: Bool) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let member = directory.appendingPathComponent("VHDX Fixture.txt")
        try Data("Generated VHDX guest data.\n".utf8).write(to: member, options: .withoutOverwriting)
        let author = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("vhdx-fixture"))
        let selection = try await author.observeSelection([directory, member], preventingMaterialization: true)
        let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let sector: BlankDiskImageOptions.LogicalSectorSize = fourKiB ? .fourKiB : .bytes512
        let capacity = BlankDiskImageOptions.Layout.guidExFAT.minimumSizeMiB(for: sector)
        guard let input = entries.first(where: { $0.url == member }), let size = BlankDiskImageOptions.Size(rawValue: capacity)
        else { throw Failure.invalid }
        let generated = try await author.prepareBlankDiskImage(.init(layout: .guidExFAT, size: size, volumeLabel: "Checked",
            logicalSectorSize: sector), named: "Original GUID.img", in: directory, observing: selection,
            including: [input], chosenCloudRoots: [])
        let created = await author.performReceivedFile(generated)
        try require(created.result.disposition == .succeeded, "Create a populated raw disk")
        let source = generated.destination, output = directory.appendingPathComponent("Fixed VHDX Copy.vhdx")
        let originalSHA = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        }.value
        browser.loadLocation()
        try await wait("List the raw image") { !browser.isLoading && browser.rowsByURL[source] != nil }
        let action = #selector(BrowserViewController.convertRawImageToVHDX(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        try require(browser.validateMenuItem(menu) && NSApp.sendAction(action, to: browser, from: menu), "Review a new fixed VHDX")
        try await wait("Show the new VHDX name review") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let create = find("Create", in: review) else { throw Failure.missingButton }
        create.performClick(nil)
        try await wait("Publish the checked VHDX") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }),
              let record = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let checked = try await VHDXDiskImage.inspectRawCopy(row, excluding: [])
        try require(checked.metadata.allocation == .fixed && checked.metadata.logicalSectorBytes == (fourKiB ? 4_096 : 512)
            && checked.metadata.capacity == UInt64(capacity) << 20 && VHDXDiskImage.acceptsFixedCopyName("Reviewed.vhdx")
            && !VHDXDiskImage.acceptsFixedCopyName("Reviewed.img")
            && BlankDiskImageOptions.maximumSizeMiB(forFilename: "Reviewed.vhdx") == nil,
            "The fixed output has checked geometry and its own filename admission")
        guard let raw = browser.displayedEntries.first(where: { $0.url == source }) else { throw Failure.invalid }
        let rawLayout = try await RawDiskImageLayout.inspect(raw, excluding: [])
        let direct = try await checked.metadata.inspectGuestLayout(row, excluding: [])
        try require(direct == rawLayout && direct.partitions.first?.exFATBootRecord?.rootMetadata?.volumeLabel == "Checked",
            "Direct VHDX inspection did not read the original GUID and exFAT layout")
        try await verifyVHDXGuestProperties(row, settings: browser.settings)
        if !fourKiB { try await verifyDynamicVHDXGuest(from: output, in: directory, comparing: rawLayout) }
        let preserved = try await Task.detached {
            let contents = try FileHandle(forReadingFrom: output)
            defer { try? contents.close() }
            try contents.seek(toOffset: 4 << 20)
            let guest = try contents.readToEnd()
            return try guest.map { SHA256.hash(data: $0) } == originalSHA
                && SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == originalSHA
        }.value
        try require(preserved, "The VHDX preserves every original guest byte")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && FileManager.default.fileExists(atPath: source.path), "Cold Undo removes only the VHDX copy")
    }

    private static func verifyVHDXGuestProperties(_ row: FileEntry, settings: BrowserSettings) async throws {
        let properties = FilePropertiesWindowController(settings: settings, copyPaths: { _ in })
        guard let window = properties.window else { throw Failure.invalid }
        defer { window.close() }
        properties.show(urls: [row.url], diskImage: .init(entry: row, excludedCloudRoots: []))
        window.setFrameOrigin(.init(x: -12000, y: -12000))
        func button(_ name: String) -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: window).first { $0.name == name }
        }
        try await wait("Show VHDX metadata control") { !properties.model.isLoading && button("Check Metadata") != nil }
        try require(button("Check Metadata")?.accessibilityPerformPress() == true, "Read VHDX metadata")
        try await wait("Offer the verified guest layout") { button("Check Guest Layout") != nil }
        try require(button("Check Guest Layout")?.accessibilityPerformPress() == true, "Read the guest layout in Properties")
        try await wait("Show VHDX metadata with checked guest filesystem information") {
            let text = UIVerification.ownedAccessibilityTexts(in: window).joined(separator: " ")
            return text.contains("Fixed VHDX") && text.contains("Guest Layout") && text.contains("GUID Partition Map")
                && text.contains("Volume label: Checked")
        }
    }

    private static func verifyDynamicVHDXGuest(from original: URL, in directory: URL, comparing expected: RawDiskImageLayout) async throws {
        let copy = directory.appendingPathComponent("Sparse Guest.vhdx")
        try await Task.detached {
            try FileManager.default.copyItem(at: original, to: copy)
            let file = try FileHandle(forUpdating: copy)
            defer { try? file.close() }
            let block: UInt64 = 1 << 20, slot: UInt64 = 10
            try file.seek(toOffset: (4 + slot) * block)
            guard let empty = try file.read(upToCount: Int(block)), empty.count == Int(block), empty.allSatisfy({ $0 == 0 })
            else { throw Failure.invalid }
            let fileParameters = 3 * block + (64 << 10)
            try file.seek(toOffset: fileParameters)
            guard try file.read(upToCount: 8) == Data([0, 0, 16, 0, 1, 0, 0, 0]) else { throw Failure.invalid }
            try file.seek(toOffset: fileParameters + 4)
            try file.write(contentsOf: Data(count: 4))
            try file.seek(toOffset: 2 * block + 8 * slot)
            try file.write(contentsOf: Data(count: 8))
            try file.synchronize()
        }.value
        let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let listing = rows.first(where: { $0.url == copy }) else { throw Failure.invalid }
        let metadata = try await VHDXDiskImage.inspect(listing, excluding: [])
        let direct = try await metadata.inspectGuestLayout(listing, excluding: [])
        try require(metadata.allocation == .dynamic && direct == expected, "Unallocated VHDX blocks changed the checked layout")
    }

    enum DetachedGUIDCopyCase { case primaryMBR, appleMap, toMBR, standaloneVolume, sectorSize, toVHD, toRaw, toDMG, fromDMG }

    static func verifyQCOW2RoundTrip(in browser: BrowserViewController, root: URL) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let author = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("qcow2-copy-fixture"))
        let selected = try await author.observeSelection([directory], preventingMaterialization: true)
        guard let size = BlankDiskImageOptions.Size(rawValue: 64) else { throw Failure.invalid }
        let input = try await author.prepareBlankDiskImage(.init(layout: .guidExFAT, size: size, volumeLabel: "Check QCOW2"),
            named: "Input.img", in: directory, observing: selected, chosenCloudRoots: [])
        try require(await author.performReceivedFile(input).result.disposition == .succeeded, "Create a checked raw fixture")
        let inputURL = input.destination
        let digest = try await Task.detached { SHA256.hash(data: try Data(contentsOf: inputURL, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("Show the generated raw image") { !browser.isLoading && browser.rowsByURL[inputURL] != nil }
        guard let source = browser.displayedEntries.first(where: { $0.url == inputURL }) else { throw Failure.invalid }
        let original = try await RawDiskImageLayout.inspect(source, excluding: [])
        let action = #selector(BrowserViewController.convertQCOW2Image(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        func review(_ file: URL) async throws -> NSView {
            browser.focusBrowserContent()
            browser.renderFilePresentation(selection: [file])
            try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command), "Review the detached copy")
            try await wait("Review the output filename") {
                find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        let cancelled = try await review(inputURL)
        guard let cancel = find("Cancel", in: cancelled) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the disk image conversion") { browser.operationPreparationTask == nil }
        try require(browser.lastRecoveryRecordID == nil, "Cancel produced a recovery record")
        let encoded = directory.appendingPathComponent("QCOW2 Copy.qcow2"), raw = directory.appendingPathComponent("Raw QCOW2 Copy.img")
        for (from, to) in [(inputURL, encoded), (encoded, raw)] {
            let form = try await review(from)
            guard let publish = find("Create", in: form), let name = UIVerification.viewTree(from: form).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "Full name, including extension" }) else { throw Failure.missingButton }
            let wrong = to == raw ? "Wrong.qcow2" : "Wrong.img"
            for value in [wrong, to.lastPathComponent] {
                name.stringValue = value
                name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
                try require(publish.isEnabled == (value != wrong), "Require the reviewed output format")
            }
            publish.performClick(nil)
            try await wait("Publish the checked copy") {
                browser.operationTask == nil && browser.operationPreparationTask == nil && !browser.isLoading && browser.rowsByURL[to] != nil
            }
            guard let row = browser.displayedEntries.first(where: { $0.url == to }) else { throw Failure.invalid }
            let checked = try await RawDiskImageLayout.inspect(row, excluding: [])
            try require(checked.imageFormat == (to == raw ? .raw : .qcow2) && checked.partitions == original.partitions
                && checked.diskGUID == original.diskGUID && checked.byteCount == original.byteCount, "The virtual disk layout changed")
        }
        let equal = try await Task.detached {
            try [inputURL, raw].allSatisfy { SHA256.hash(data: try Data(contentsOf: $0, options: .mappedIfSafe)) == digest }
        }.value
        try require(equal, "Preserve exact raw bytes across both conversions")
        guard let record = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let undone = await RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")).undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: raw.path)
            && FileManager.default.fileExists(atPath: encoded.path), "Undo removes the selected output and keeps its source")
    }

    static func verifyDetachedGUIDCopy(in browser: BrowserViewController, root: URL, mode: DetachedGUIDCopyCase,
        wrapping fatLayout: BlankDiskImageOptions.Layout? = nil, fourKiB: Bool = false, fixedVHDForMBR: Bool = false,
        qcow2Source: Bool = false, extendedMBR: Bool = false, readOnlyDMGForMBR: Bool = false) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let suffix = switch mode {
        case .toRaw: "vhd"
        case .toMBR where fixedVHDForMBR: "vhd"
        case .toMBR where readOnlyDMGForMBR: "dmg"
        case .primaryMBR where readOnlyDMGForMBR: "dmg"
        case .fromDMG: "dmg"
        default: "img"
        }
        let authored = directory.appendingPathComponent("Original." + suffix)
        let outputName: String
        let layout: BlankDiskImageOptions.Layout
        let action: Selector
        switch mode {
        case .primaryMBR:
            outputName = "GUID Image.img"
            layout = extendedMBR ? .mbrExFAT : .mbrExt4
            action = #selector(BrowserViewController.convertMBRImageToGUID(_:))
        case .appleMap:
            outputName = "GUID Image.img"
            layout = .appleMapHFSX
            action = #selector(BrowserViewController.convertMBRImageToGUID(_:))
        case .toMBR:
            outputName = fixedVHDForMBR ? "MBR Image.vhd" : "MBR Image.img"
            layout = .guidExt4
            action = #selector(BrowserViewController.convertGUIDImageToMBR(_:))
        case .standaloneVolume:
            outputName = "GUID Volume.img"
            layout = fatLayout ?? .volumeExt4
            action = #selector(BrowserViewController.wrapVolumeInGUIDImage(_:))
        case .sectorSize:
            outputName = "512-byte GUID Image.img"
            layout = .guidExt4
            action = #selector(BrowserViewController.changeGUIDImageSectorSize(_:))
        case .toVHD, .toRaw:
            outputName = mode == .toRaw ? "Raw Image Copy.img" : "Fixed VHD Copy.vhd"
            layout = .guidExt4
            action = #selector(BrowserViewController.convertFixedVHDImage(_:))
        case .toDMG, .fromDMG:
            outputName = mode == .toDMG ? "Read-Only Disk Copy.dmg" : "Raw Disk Copy.img"
            layout = .guidExt4
            action = #selector(BrowserViewController.convertReadOnlyDMG(_:))
        }
        let output = directory.appendingPathComponent(outputName)
        let author = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("guid-copy-fixture"))
        let selected: [FileEntry]
        if fatLayout != nil {
            let file = directory.appendingPathComponent("CHECK.TXT")
            try Data((0..<3_151).map(UInt8.init(truncatingIfNeeded:))).write(to: file, options: .withoutOverwriting)
            let found = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let member = found.first(where: { $0.url == file }) else { throw Failure.invalid }
            selected = [member]
        } else { selected = [] }
        let selection = try await author.observeSelection([directory] + selected.map(\.url), preventingMaterialization: true)
        let imageMiB = extendedMBR ? 160 : fourKiB && layout == .volumeFAT32 ? 257 : 96
        guard let capacity = BlankDiskImageOptions.Size(rawValue: imageMiB), browser.recoverableFileOperations != nil else {
            throw Failure.invalid
        }
        let label = mode == .appleMap ? "Mac Data" : (extendedMBR ? "PRIMARY" : (fatLayout == nil ? "Original ext4" : "IMAGECHECK"))
        let options = BlankDiskImageOptions(layout: layout, size: capacity, volumeLabel: label,
            trailingUnallocatedMiB: extendedMBR ? 80 : mode == .standaloneVolume ? 0 : 8,
            logicalSectorSize: mode == .sectorSize || fourKiB ? .fourKiB : .bytes512)
        let plan = try await author.prepareBlankDiskImage(options, named: authored.lastPathComponent, in: directory,
            observing: selection, including: selected, chosenCloudRoots: [])
        let seed = await author.performReceivedFile(plan)
        try require(seed.result.disposition == .succeeded, "Create the generated source volume")
        if extendedMBR { try await addGeneratedLogicalVolume(to: authored, in: root, using: author) }
        let original = qcow2Source ? try await makeQCOW2(from: authored, using: author) : authored
        let checksum = try await Task.detached { SHA256.hash(data: try Data(contentsOf: original, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the original image") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[original] != nil
        }
        guard let source = browser.displayedEntries.first(where: { $0.url == original }) else { throw Failure.invalid }
        let before = try await RawDiskImageLayout.inspect(source, excluding: [])
        guard let prior = before.partitions.first(where: { mode != .appleMap || $0.kind == .appleHFS }) else { throw Failure.invalid }
        let correctInput = switch mode {
        case .primaryMBR: before.scheme == .masterBootRecord
        case .appleMap: before.scheme == .applePartitionMap
        case .toMBR: before.scheme == .guid && before.logicalSectorBytes == 512
        case .standaloneVolume: before.scheme == .volumeOnly
        case .sectorSize: before.scheme == .guid && before.logicalSectorBytes == 4_096
        case .toVHD, .toRaw:
            before.scheme == .guid && before.logicalSectorBytes == 512 && before.imageFormat == (mode == .toRaw ? .fixedVHD : .raw)
        case .toDMG, .fromDMG:
            before.scheme == .guid && before.logicalSectorBytes == 512 && before.imageFormat == (mode == .fromDMG ? .udif : .raw)
        }
        let sourceFilesystem = if extendedMBR {
            before.partitions.map(\.id) == [1, 5]
                && before.partitions.allSatisfy { $0.exFATBootRecord?.rootMetadata != nil }
        } else if mode == .appleMap { prior.hfsVolumeHeader?.format == .hfsX }
        else { switch fatLayout {
        case .volumeExFAT: prior.exFATBootRecord?.rootMetadata?.volumeLabel == "IMAGECHECK"
        case .volumeFAT32: prior.fat32BootRecord?.allocation?.checkedMirror == true
        default: prior.ext4Superblock?.uuid != nil
        } }
        try require(correctInput && sourceFilesystem, "Identify the original filesystem")
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        func review() async throws -> NSView {
            browser.focusBrowserContent()
            browser.renderFilePresentation(selection: [original])
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Dispatch the checked disk image conversion")
            try await wait("Review the converted image name") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
            }
            guard let content = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return content
        }
        let cancelled = try await review()
        guard let cancel = find("Cancel", in: cancelled) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the conversion") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(!FileManager.default.fileExists(atPath: output.path) && browser.lastRecoveryRecordID == nil,
            "Cancel created an image or record")
        let accepted = try await review()
        if extendedMBR {
            try require(UIVerification.viewTree(from: accepted).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains("including 1 logical volume")
                    && (!qcow2Source || $0.stringValue.contains("QCOW2 source stays in place")) },
                "The conversion review did not identify the logical volume and source container")
        }
        if readOnlyDMGForMBR, mode == .primaryMBR {
            try require(UIVerification.viewTree(from: accepted).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains("read-only DMG source stays in place") },
                "The conversion review identifies the preserved DMG source")
        }
        if mode == .appleMap {
            try require(UIVerification.viewTree(from: accepted).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains("Apple Partition Map") && $0.stringValue.contains("Mac OS Extended")
                    && (!qcow2Source || $0.stringValue.contains("QCOW2 source stays in place")) },
                "The conversion review did not identify the checked Apple data map")
        }
        if fatLayout != nil {
            try require(UIVerification.viewTree(from: accepted).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains("updates boot offsets") }, "The wrap review did not explain the boot offset change")
        }
        guard let create = find("Create", in: accepted), create.isEnabled else { throw Failure.missingButton }
        create.performClick(nil)
        try await wait("Publish the converted disk image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.displayedEntries.contains { $0.url == output }
        }
        guard let created = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let after = try await RawDiskImageLayout.inspect(created, excluding: [])
        let start = 1 << 20
        let expectedExtent = mode == .standaloneVolume ? UInt64(start)..<(UInt64(start) + before.byteCount) : prior.bytes
        let addedBytes: UInt64 = switch mode {
        case .primaryMBR, .appleMap: 1 << 20
        case .standaloneVolume: 2 << 20
        case .sectorSize, .toMBR: 0
        case .toVHD, .toRaw, .toDMG, .fromDMG: 0
        }
        try require(after.scheme == (mode == .toMBR ? .masterBootRecord : .guid) && (after.diskGUID == nil) == (mode == .toMBR)
            && after.byteCount == before.byteCount + addedBytes
            && after.partitions.count == (extendedMBR ? 2 : 1) && after.partitions.first?.bytes == expectedExtent
            && after.partitions.first?.kind == (mode == .appleMap ? .macOSExtended : (fatLayout == nil && !extendedMBR ? .linuxData : .basicData))
            && after.partitions.first?.ext4Superblock == prior.ext4Superblock
            && after.partitions.first?.fat32BootRecord == prior.fat32BootRecord
            && after.partitions.first?.exFATBootRecord == prior.exFATBootRecord
            && after.partitions.first?.hfsVolumeHeader == prior.hfsVolumeHeader, "The new partition map changed the reviewed volume")
        if extendedMBR {
            try require(after.partitions.map(\.id) == [1, 5] && after.partitions.map(\.bytes) == before.partitions.map(\.bytes)
                && after.partitions.map(\.exFATBootRecord) == before.partitions.map(\.exFATBootRecord),
                "The new GUID table did not keep the checked logical volume")
        }
        if fourKiB {
            try require(before.logicalSectorBytes == 4_096 && after.logicalSectorBytes == 4_096,
                "The wrapped volume lost its original sector geometry")
        }
        if mode == .sectorSize {
            try require(after.logicalSectorBytes == 512 && after.diskGUID == before.diskGUID && after.partitions == before.partitions,
                "The conversion did not preserve the table identities or produce 512-byte sectors")
        }
        if mode == .toVHD || mode == .toRaw {
            try require(after.logicalSectorBytes == 512 && after.diskGUID == before.diskGUID && after.partitions == before.partitions
                && after.imageFormat == (mode == .toRaw ? .raw : .fixedVHD)
                && (after.fixedVHDIdentifier == nil) == (mode == .toRaw), "The container conversion changed the disk or lost its footer")
        }
        if fixedVHDForMBR {
            try require(after.imageFormat == .fixedVHD && after.fixedVHDIdentifier != nil
                && after.fixedVHDIdentifier == before.fixedVHDIdentifier, "The converted MBR copy did not retain the original VHD identifier")
        }
        if qcow2Source {
            try require(before.imageFormat == .qcow2 && after.imageFormat == .raw,
                "Convert the checked QCOW2 guest to raw without changing the original container")
        }
        if readOnlyDMGForMBR {
            try require(before.imageFormat == .udif && after.imageFormat == .raw,
                "Convert the checked DMG guest to raw without changing the original container")
        }
        if mode == .toDMG || mode == .fromDMG {
            try require(after.logicalSectorBytes == 512 && after.diskGUID == before.diskGUID && after.partitions == before.partitions
                && after.imageFormat == (mode == .toDMG ? .udif : .raw), "The read-only DMG conversion changed the checked map")
        }
        let stable = try await Task.detached {
            let old = try Data(contentsOf: original, options: .mappedIfSafe), new = try Data(contentsOf: output, options: .mappedIfSafe)
            guard SHA256.hash(data: old) == checksum else { return false }
            switch mode {
            case .standaloneVolume:
                var wrapped = Data(new[start..<(start + old.count)])
                let sector = fourKiB ? 4_096 : 512
                let offsets: [Range<Int>] = switch fatLayout {
                case .volumeFAT32: [28..<32, (6 * sector + 28)..<(6 * sector + 32)]
                case .volumeExFAT: [64..<72, (12 * sector + 64)..<(12 * sector + 72),
                                   (11 * sector)..<(12 * sector), (23 * sector)..<(24 * sector)]
                default: []
                }
                let firstLBA: UInt32? = offsets.first.map { field in
                    wrapped.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: field.lowerBound, as: UInt32.self)) }
                }
                for field in offsets { wrapped.replaceSubrange(field, with: old[field]) }
                return wrapped == old && (firstLBA == nil || firstLBA == UInt32(start / sector))
            case .primaryMBR, .appleMap:
                let source = qcow2Source ? try Data(contentsOf: authored, options: .mappedIfSafe) : old
                let payload = (34 * 512)..<Int(before.byteCount)
                return source[payload] == new[payload]
            case .toMBR:
                let guest = Int(before.byteCount), tail = (guest - 33 * 512)..<guest
                let payload = (34 * 512)..<tail.lowerBound
                let source = if qcow2Source { try Data(contentsOf: authored, options: .mappedIfSafe) }
                    else if readOnlyDMGForMBR { old.prefix(guest) }
                    else { old }
                return source.count == new.count && source[payload] == new[payload] && new[(512..<(34 * 512))].allSatisfy { $0 == 0 }
                    && new[tail].allSatisfy { $0 == 0 } && source[guest...] == new[guest...]
            case .sectorSize:
                let payload = (16_384 + 2 * 4_096)..<(old.count - 16_384 - 4_096)
                return old[payload] == new[payload]
            case .toVHD: return new.count == old.count + 512 && new.prefix(old.count) == old
            case .toRaw: return new.count == old.count - 512 && old.prefix(new.count) == new
            case .toDMG: return new.count > old.count && new.prefix(old.count) == old
            case .fromDMG: return new.count < old.count && old.prefix(new.count) == new
            }
        }.value
        try require(stable, "The conversion altered unrelated bytes")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo did not retire the converted image")
    }

    private static func addGeneratedLogicalVolume(to image: URL, in root: URL, using engine: RecoverableFileOperations) async throws {
        let scratch = root.appendingPathComponent("source-volume", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        guard let size = BlankDiskImageOptions.Size(rawValue: 64) else { throw Failure.invalid }
        let volume = try await engine.prepareBlankDiskImage(.init(layout: .volumeExFAT, size: size, volumeLabel: "Logical"),
            named: "Logical.img", in: scratch, observing: engine.observeSelection([scratch], preventingMaterialization: true),
            chosenCloudRoots: [])
        try require(await engine.performReceivedFile(volume).result.disposition == .succeeded, "Create the generated logical filesystem")
        try await Task.detached {
            let writer = try FileHandle(forUpdating: image), reader = try FileHandle(forReadingFrom: volume.destination)
            defer { try? writer.close(); try? reader.close() }
            let ebr = UInt64(80 << 20), guest = UInt64(81 << 20)
            func write(_ value: UInt32, into table: inout Data, at offset: Int) {
                withUnsafeBytes(of: value.littleEndian) { table.replaceSubrange(offset..<(offset + 4), with: $0) }
            }
            guard var primary = try writer.read(upToCount: 512), primary.count == 512,
                  primary[462..<510].allSatisfy({ $0 == 0 }) else { throw Failure.invalid }
            primary[466] = 0x0f
            write(UInt32(ebr / 512), into: &primary, at: 470)
            write(UInt32((80 << 20) / 512), into: &primary, at: 474)
            var record = Data(count: 512)
            record[450] = 0x07; record[510] = 0x55; record[511] = 0xaa
            write(UInt32((guest - ebr) / 512), into: &record, at: 454)
            write(UInt32((64 << 20) / 512), into: &record, at: 458)
            try writer.seek(toOffset: 0); try writer.write(contentsOf: primary)
            try writer.seek(toOffset: ebr); try writer.write(contentsOf: record)
            try writer.seek(toOffset: guest)
            while let bytes = try reader.read(upToCount: 256 << 10), !bytes.isEmpty {
                try writer.write(contentsOf: bytes)
            }
            try writer.synchronize()
        }.value
    }

    private static func makeFixedVHDX(from source: URL, using engine: RecoverableFileOperations) async throws -> URL {
        let directory = source.deletingLastPathComponent()
        let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let row = entries.first(where: { $0.url == source }) else { throw Failure.invalid }
        let observed = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let offer = try await VHDXDiskImage.inspectFixedCopy(row, excluding: [])
        let plan = try await offer.prepareCopy(of: row, named: "Original.vhdx", observing: observed, excluding: [], using: engine)
        try require(await engine.performReceivedFile(plan).result.disposition == .succeeded, "Build the generated fixed VHDX")
        return plan.destination
    }

    private static func makeQCOW2(from source: URL, using engine: RecoverableFileOperations) async throws -> URL {
        let directory = source.deletingLastPathComponent()
        let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let row = entries.first(where: { $0.url == source }) else { throw Failure.invalid }
        let observed = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let offer = try await QCOW2Conversion.inspect(row, excluding: [])
        let plan = try await offer.prepareCopy(of: row, named: "Original.qcow2", observing: observed, excluding: [], using: engine)
        try require(await engine.performReceivedFile(plan).result.disposition == .succeeded, "Build the generated QCOW2")
        return plan.destination
    }

    static func verifyPartitionImageEditing(in browser: BrowserViewController, root: URL,
                                               adding format: BlankDiskImageOptions.PartitionFormat? = nil,
                                               addingEFI: Bool = false,
                                               multipleGaps: Bool = false, masterBootRecord: Bool = false, appleMap: Bool = false,
                                               shrinking: Bool = false, sectorBytes: Int = 512, fixedVHD: Bool = false,
                                               fixedVHDX: Bool = false, qcow2: Bool = false, rawSuffix: Bool = false,
                                               readOnlyDMG: Bool = false) async throws {
        let addingPartition = format != nil || addingEFI
        let largeFAT = format == .fat32 && sectorBytes == 4_096
        let fourKiBEFI = addingEFI && sectorBytes == 4_096
        let partitionMiB = fourKiBEFI ? 300 : addingEFI ? BlankDiskImageOptions.efiSystemPartitionMiB : largeFAT ? 257 : 64
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let generated = directory.appendingPathComponent(fixedVHD ? "Original.vhd" : readOnlyDMG ? "Original.dmg" : "Original.img")
        let raw = rawSuffix ? directory.appendingPathComponent("Original.raw") : generated
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("guid-growth-fixture"))
        if !multipleGaps {
            let observed = try await fixture.observeSelection([directory], preventingMaterialization: true)
            guard let capacity = BlankDiskImageOptions.Size(rawValue: addingEFI ? 384 : addingPartition || shrinking ? 160 : 128) else {
                throw Failure.invalid
            }
            let layout: BlankDiskImageOptions.Layout = if appleMap { .appleMapHFSX }
                else if masterBootRecord { .fat16 } else { .guidFAT16 }
            let options = BlankDiskImageOptions(layout: layout, size: capacity, volumeLabel: "Resize",
                trailingUnallocatedMiB: addingEFI ? 288 : addingPartition || shrinking ? 80 : appleMap ? 32 : 0)
            let input = try await fixture.prepareBlankDiskImage(options, named: generated.lastPathComponent, in: directory,
                observing: observed, chosenCloudRoots: [])
            let created = await fixture.performReceivedFile(input)
            try require(created.result.disposition == .succeeded, "Create the generated disk image source")
            if rawSuffix { try await Task.detached { try FileManager.default.moveItem(at: generated, to: raw) }.value }
        }
        let source = if fixedVHDX { try await makeFixedVHDX(from: raw, using: fixture) }
            else if qcow2 { try await makeQCOW2(from: raw, using: fixture) } else { raw }
        guard let engine = browser.recoverableFileOperations else { throw Failure.invalid }
        let outputName = (addingEFI ? "Image with EFI Partition" : addingPartition ? "Two Volumes" : shrinking ? "Shrunk" : "Grown")
            + (fixedVHD ? ".vhd" : ".img")
        let output = directory.appendingPathComponent(outputName)
        let initialDigest = try await Task.detached { SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the original disk image") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[source] != nil
        }
        guard let original = browser.displayedEntries.first(where: { $0.url == raw }) else { throw Failure.invalid }
        let layout = try await RawDiskImageLayout.inspect(original, excluding: [])
        try require(layout.logicalSectorBytes == sectorBytes, "The image fixture reported the wrong logical sector size")
        let size = Int(layout.byteCount >> 20)
        let targetSize = shrinking ? 128 : size + 2
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        if readOnlyDMG {
            try require(layout.imageFormat == .udif && browser.canAddPartitionToImage
                && browser.canFormatPartitionInImage && browser.canRemovePartitionInImage,
                "A checked DMG supports separate partition copies")
        }
        let action: Selector
        if addingPartition { action = #selector(BrowserViewController.addPartitionToImage(_:)) }
        else if shrinking { action = #selector(BrowserViewController.shrinkGUIDImageToNewFile(_:)) }
        else { action = #selector(BrowserViewController.growGUIDImageToNewFile(_:)) }
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        func chooseSize() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Dispatch the checked disk-image command")
            try await wait("Review the current and new image sizes") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        let first = try await chooseSize()
        guard let cancel = find("Cancel", in: first) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel leaving the original image") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(!FileManager.default.fileExists(atPath: output.path) && browser.lastRecoveryRecordID == nil,
            "Cancel created a disk image or a recovery record")
        browser.focusBrowserContent()
        let second = try await chooseSize()
        let fields = UIVerification.viewTree(from: second).compactMap { $0 as? NSTextField }
        if appleMap {
            try require(fields.contains { $0.stringValue.contains("Apple Partition Map") },
                "The capacity review did not identify the Apple Partition Map")
        }
        let sizeLabel = addingPartition ? "Partition size (MiB)" : "New image size (MiB)"
        guard let sizeField = fields.first(where: { $0.accessibilityLabel() == sizeLabel }),
              let advance = find("Continue", in: second) else { throw Failure.missingButton }
        if multipleGaps {
            guard let locations = UIVerification.viewTree(from: second).compactMap({ $0 as? NSPopUpButton })
                .first(where: { $0.accessibilityLabel() == "Unallocated space" }) else { throw Failure.missingButton }
            let middleSize = fourKiBEFI ? 320 : largeFAT ? 264 : 80
            try require(locations.itemTitles == ["Starts at 1 MiB · Up to 79 MiB",
                "Starts at 96 MiB · Up to \(middleSize) MiB"],
                "The chooser omitted a gap or offered an undersized one")
            sizeField.stringValue = "80"
            sizeField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: sizeField))
            try require(!advance.isEnabled, "The leading gap admitted too large a partition")
            locations.selectItem(at: 1)
            try require(locations.sendAction(locations.action, to: locations.target) && advance.isEnabled,
                "The middle gap did not revalidate the size")
        }
        sizeField.stringValue = String(addingPartition ? 63 : size)
        sizeField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: sizeField))
        try require(!advance.isEnabled, "The capacity sheet accepted an unavailable size")
        sizeField.stringValue = String(addingPartition ? 64 : targetSize)
        sizeField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: sizeField))
        if addingEFI {
            guard let formats = UIVerification.viewTree(from: second).compactMap({ $0 as? NSPopUpButton })
                .first(where: { $0.accessibilityLabel() == "Volume format" }) else { throw Failure.missingButton }
            let efi = "EFI System Partition"
            try require(formats.itemTitles.contains(efi), "The checked gap did not offer an EFI system partition")
            formats.selectItem(withTitle: efi)
            try require(formats.sendAction(formats.action, to: formats.target) && advance.isEnabled
                && !sizeField.isEnabled && sizeField.stringValue == String(partitionMiB), "The EFI format did not fix the reviewed size")
            formats.selectItem(withTitle: BlankDiskImageOptions.PartitionFormat.exFAT.rawValue)
            try require(formats.sendAction(formats.action, to: formats.target) && sizeField.isEnabled
                && sizeField.stringValue == "64", "Returning to an ordinary volume did not restore its size")
            formats.selectItem(withTitle: efi)
            try require(formats.sendAction(formats.action, to: formats.target), "Resume the reviewed EFI format")
        } else if let format {
            guard let label = fields.first(where: { $0.accessibilityLabel() == "Volume name" }),
                  let formats = UIVerification.viewTree(from: second).compactMap({ $0 as? NSPopUpButton })
                    .first(where: { $0.accessibilityLabel() == "Volume format" }) else { throw Failure.missingButton }
            let expected: [BlankDiskImageOptions.PartitionFormat] = if masterBootRecord { [.exFAT, .fat32, .fat16, .ext4] }
                else if largeFAT { [.exFAT, .fat32, .hfsPlus, .hfsX, .ext4, .apfs, .apfsCaseSensitive] }
                else if sectorBytes == 4_096 { [.exFAT, .hfsPlus, .hfsX, .ext4, .apfs, .apfsCaseSensitive] }
                else { BlankDiskImageOptions.PartitionFormat.allCases }
            try require(formats.itemTitles == expected.map(\.rawValue),
                "The partition form did not show the supported formats")
            label.stringValue = ""
            label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
            try require(!advance.isEnabled, "The new partition review accepted an empty volume name")
            label.stringValue = "資料"
            label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
            try require(advance.isEnabled == (expected.first?.volumeName("資料") != nil),
                "The default format did not validate the Unicode name")
            formats.selectItem(withTitle: format.rawValue)
            try require(formats.sendAction(formats.action, to: formats.target), "The format selection did not revalidate the name")
            if format.volumeName("資料") == nil {
                try require(!advance.isEnabled, "The selected format accepted an unsupported volume name")
                label.stringValue = "New Data"
                label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
            }
            if format == .apfs || format == .apfsCaseSensitive {
                try enterAPFSPartitionAllocation(in: fields, capacityMiB: partitionMiB, advance: advance)
            }
            if largeFAT {
                sizeField.stringValue = String(partitionMiB - 1)
                sizeField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: sizeField))
                try require(!advance.isEnabled, "The FAT32 volume sheet accepted too few logical sectors")
                sizeField.stringValue = String(partitionMiB)
                sizeField.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: sizeField))
                guard let locations = UIVerification.viewTree(from: second).compactMap({ $0 as? NSPopUpButton })
                    .first(where: { $0.accessibilityLabel() == "Unallocated space" }) else { throw Failure.missingButton }
                locations.selectItem(at: 0)
                try require(locations.sendAction(locations.action, to: locations.target) && !advance.isEnabled,
                    "The smaller gap accepted the reviewed FAT32 volume")
                locations.selectItem(at: 1)
                try require(locations.sendAction(locations.action, to: locations.target),
                    "The larger FAT32 gap did not revalidate")
            }
        }
        try require(advance.isEnabled, "The capacity sheet refused a valid reviewed value")
        advance.performClick(nil)
        try await wait("Review the new image filename") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let name = UIVerification.viewTree(from: review).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "Full name, including extension" }),
              let publish = find("Create", in: review) else { throw Failure.missingButton }
        if fixedVHD {
            try require(UIVerification.viewTree(from: review).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains("fixed VHD footer") }, "Identify the checked VHD wrapper")
        }
        if addingEFI {
            try require(name.stringValue == output.lastPathComponent && UIVerification.viewTree(from: review)
                .compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Use one image at a time.") },
                "The EFI review did not preserve the replacement-image warning")
        }
        if fixedVHDX || qcow2 || readOnlyDMG {
            let format = fixedVHDX ? "VHDX" : readOnlyDMG ? "DMG" : "QCOW2"
            let note = addingPartition ? "raw image with the existing \(format) partitions" : "MiB raw image beside"
            try require(UIVerification.viewTree(from: review).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains(note) }, "Identify the raw output")
            name.stringValue = "Wrong.\(source.pathExtension)"
            name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
            try require(!publish.isEnabled, "The separate raw image used the source container’s extension")
        }
        name.stringValue = output.lastPathComponent
        name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
        try require(publish.isEnabled, "The new image name was refused")
        publish.performClick(nil)
        try await wait("Publish the changed image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.displayedEntries.contains { $0.url == output }
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let id = browser.lastRecoveryRecordID else {
            throw Failure.invalid
        }
        let changed = try await RawDiskImageLayout.inspect(row, excluding: [])
        let addedStart = UInt64(multipleGaps || addingEFI ? 96 : 80) << 20
        if addingEFI {
            guard let system = changed.partitions.first(where: { $0.kind == .efi }) else { throw Failure.invalid }
            try require(changed.scheme == .guid && changed.logicalSectorBytes == sectorBytes
                && changed.byteCount == layout.byteCount && changed.diskGUID == layout.diskGUID
                && changed.partitions.filter { $0.id != system.id } == layout.partitions
                && system.bytes == addedStart..<(addedStart + UInt64(partitionMiB << 20))
                && system.fat32BootRecord?.volumeLabel == "EFI"
                && (!fourKiBEFI || system.fat32BootRecord?.clusterBytes == 4_096)
                && system.fat32BootRecord?.allocation?.checkedMirror == true,
                "The separate image did not preserve its partitions or add the checked FAT32 ESP")
        } else if let format {
            guard let added = changed.partitions.first(where: { $0.bytes.lowerBound == addedStart }) else { throw Failure.invalid }
            let label: String?
            switch format {
            case .exFAT: label = added.exFATBootRecord?.rootMetadata?.volumeLabel
            case .fat32: label = added.fat32BootRecord?.volumeLabel
            case .ext4: label = added.ext4Superblock?.volumeLabel
            case .apfs, .apfsCaseSensitive:
                guard let volumes = added.apfsHeader?.volumes, volumes.count == 1, let volume = volumes.first else { throw Failure.invalid }
                try require(volume.role == .unassigned && volume.encryptionFlags == .unencrypted
                    && volume.caseSensitive == (format == .apfsCaseSensitive) && volume.reportedFiles == 0
                    && volume.space?.reserveBytes == 16 << 20 && volume.space?.quotaBytes == 48 << 20,
                    "The added APFS volume did not preserve its checked initial state")
                label = volume.name
            default: throw Failure.invalid
            }
            let expectedLabel = format.volumeName("資料") ?? format.volumeName("New Data")
            try require(changed.scheme == layout.scheme && changed.logicalSectorBytes == sectorBytes
                && changed.byteCount == layout.byteCount && changed.diskGUID == layout.diskGUID
                && changed.imageFormat == (readOnlyDMG ? .raw : layout.imageFormat) && changed.fixedVHDIdentifier == layout.fixedVHDIdentifier
                && changed.partitions.filter({ $0.id != added.id }) == layout.partitions
                && added.bytes == addedStart..<(addedStart + UInt64(partitionMiB << 20))
                && expectedLabel != nil && label == expectedLabel,
                "The new partition layout did not preserve its predecessor or the reviewed volume")
        } else if appleMap {
            guard let originalTail = layout.partitions.last, let resizedTail = changed.partitions.last else { throw Failure.invalid }
            try require(changed.scheme == .applePartitionMap && changed.logicalSectorBytes == sectorBytes
                && changed.imageFormat == (fixedVHD ? .fixedVHD : .raw)
                && (!fixedVHD || changed.fixedVHDIdentifier != nil && changed.fixedVHDIdentifier != layout.fixedVHDIdentifier)
                && changed.byteCount == UInt64(targetSize) << 20 && changed.partitions.dropLast().elementsEqual(layout.partitions.dropLast())
                && originalTail.kind == .freeSpace && resizedTail.kind == .freeSpace && originalTail.id == resizedTail.id
                && resizedTail.bytes == originalTail.bytes.lowerBound..<changed.byteCount, "The resize altered a retained Apple partition")
        } else if masterBootRecord {
            try require(changed.scheme == .masterBootRecord && changed.imageFormat == (fixedVHD ? .fixedVHD : .raw)
                && changed.logicalSectorBytes == 512 && changed.byteCount == UInt64(targetSize) << 20 && changed.partitions == layout.partitions
                && (!fixedVHD || changed.fixedVHDIdentifier != nil && changed.fixedVHDIdentifier != layout.fixedVHDIdentifier),
                "The resized MBR image altered a retained partition or changed its format")
        } else {
            try require(changed.byteCount == UInt64(targetSize) << 20 && changed.diskGUID == layout.diskGUID
                && changed.imageFormat == (readOnlyDMG ? .raw : layout.imageFormat)
                && (!fixedVHD || changed.fixedVHDIdentifier != nil && changed.fixedVHDIdentifier != layout.fixedVHDIdentifier)
                && changed.partitions == layout.partitions && changed.guidUnallocatedRanges?.last?.upperBound == changed.byteCount - 16_896,
                "The resized image changed its original GUID partitions or misplaced its backup")
        }
        let preserved = try await Task.detached {
            let retained = try Data(contentsOf: source, options: .mappedIfSafe)
            let before = fixedVHDX || qcow2 ? try Data(contentsOf: raw, options: .mappedIfSafe) : retained
            let after = try Data(contentsOf: output, options: .mappedIfSafe)
            guard SHA256.hash(data: retained) == initialDigest else { return false }
            if addingPartition {
                let guestEnd = Int(layout.byteCount)
                let preceding = (masterBootRecord ? 512 : 16_384 + 2 * sectorBytes)..<Int(addedStart)
                let following = (Int(addedStart) + (partitionMiB << 20))..<(guestEnd - (masterBootRecord ? 0 : 16_384 + sectorBytes))
                return before[preceding] == after[preceding] && before[following] == after[following]
                    && (readOnlyDMG ? after.count == guestEnd : before.suffix(from: guestEnd) == after.suffix(from: guestEnd))
                    && (!masterBootRecord || before[..<462] == after[..<462] && before[478..<512] == after[478..<512])
            }
            if masterBootRecord {
                let guestBytes = Int(changed.byteCount)
                let kept = min(guestBytes, Int(layout.byteCount))
                return after.count == guestBytes + (fixedVHD ? 512 : 0) && after.prefix(kept) == before.prefix(kept)
                    && after[kept..<guestBytes].allSatisfy { $0 == 0 }
                    && (!fixedVHD || after.suffix(512) != before.suffix(512))
            }
            if appleMap, let tail = layout.partitions.last {
                let entry = tail.id * 512
                let guestBytes = Int(changed.byteCount)
                let kept = min(Int(layout.byteCount), guestBytes)
                let ranges = [0..<4, 8..<(entry + 12), (entry + 16)..<(entry + 84), (entry + 88)..<kept]
                return after.count == guestBytes + (fixedVHD ? 512 : 0) && ranges.allSatisfy { before[$0] == after[$0] }
                    && after[kept..<guestBytes].allSatisfy { $0 == 0 }
                    && (!fixedVHD || after.suffix(512) != before.suffix(512))
            }
            let stable = (2 * sectorBytes)..<(Int(min(layout.byteCount, changed.byteCount)) - 16_384 - sectorBytes)
            return before[stable] == after[stable]
                && (!fixedVHD || after.count == Int(changed.byteCount) + 512 && after.suffix(512) != before.suffix(512))
        }.value
        try require(preserved, "Editing the image altered its source or unchanged partition bytes")
        let undoEngine = addingEFI || appleMap || masterBootRecord || fixedVHDX || qcow2 || format == .apfs || format == .apfsCaseSensitive
            ? RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")) : engine
        let undo = await undoEngine.undo(recordID: id)
        try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo of the changed image failed")
        if readOnlyDMG {
            try await Task.detached {
                let input = try FileHandle(forUpdating: source)
                defer { try? input.close() }
                try input.seek(toOffset: 100 << 20)
                try input.write(contentsOf: Data([0xDB]))
                try input.synchronize()
            }.value
            let corrupt = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = corrupt.first(where: { $0.url == source }) else { throw Failure.invalid }
            do {
                if addingPartition {
                    _ = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: [])
                } else {
                    _ = try await RawDiskImageLayout.inspectCapacityResize(row, shrinking: shrinking, excluding: [])
                }
                throw UIVerification.Failure(message: "A mismatched source checksum offered an image edit")
            } catch RawDiskImageLayout.Failure.invalidLayout { }
        }
    }

    enum GeneratedPartitionEdit { case format, remove, rename }

    static func verifyMovePartitionImage(in browser: BrowserViewController, root: URL, scenario: FocusedCase) async throws {
        let appleQCOW2 = scenario == .diskImageMoveAppleQCOW2Partition
        let readOnlyDMG = scenario == .diskImageMoveDMGPartition
        let fixedVHDX = scenario == .diskImageMoveVHDXPartition
        let qcow2 = scenario == .diskImageMoveQCOW2Partition || scenario == .diskImageMoveMBRPartition || appleQCOW2
        let primaryMBR = scenario == .diskImageMoveMBRPartition, appleVHD = scenario == .diskImageMoveAppleVHDPartition
        let appleMap = scenario == .diskImageMoveApplePartition || appleVHD || appleQCOW2
        let foregroundVHD = scenario == .diskImageMovePartition, usesVHD = foregroundVHD || appleVHD
        let directory = root.appendingPathComponent("source", isDirectory: true)
        guard let window = browser.viewIfLoaded?.window else { throw Failure.missingButton }
        if foregroundVHD {
            window.center()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("partition-move-fixture"))
        let observed = try await fixture.observeSelection([directory], preventingMaterialization: true)
        guard let capacity = BlankDiskImageOptions.Size(rawValue: 136), let engine = browser.recoverableFileOperations else { throw Failure.invalid }
        let format: BlankDiskImageOptions.Layout = if appleMap { .appleMapHFSX }
            else if primaryMBR { .fat16 }
            else if readOnlyDMG || fixedVHDX { .guidExt4 }
            else { .guidFAT16 }
        let seed = try await fixture.prepareBlankDiskImage(.init(layout: format, size: capacity, volumeLabel: "Travel",
            trailingUnallocatedMiB: 68, logicalSectorSize: fixedVHDX ? .fourKiB : .bytes512),
            named: usesVHD ? "Original.vhd" : "Original.img", in: directory,
            observing: observed, chosenCloudRoots: [])
        let result = await fixture.performReceivedFile(seed)
        try require(result.result.disposition == .succeeded, "Create the detached relocation fixture")
        let guest = seed.destination
        let source: URL
        if qcow2 {
            source = try await makeQCOW2(from: guest, using: fixture)
        } else if fixedVHDX {
            source = try await makeFixedVHDX(from: guest, using: fixture)
        } else if readOnlyDMG {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let guestRow = rows.first(where: { $0.url == guest }) else { throw Failure.invalid }
            let conversion = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(guestRow, excluding: [])
            let selection = try await fixture.observeSelection([directory, guest], preventingMaterialization: true)
            let plan = try await conversion.prepareCopy(of: guestRow, named: "Original.dmg", observing: selection,
                excluding: [], using: fixture)
            let created = await fixture.performReceivedFile(plan)
            try require(created.result.disposition == .succeeded, "Create the checksummed DMG relocation fixture")
            source = plan.destination
        } else { source = guest }
        let output = directory.appendingPathComponent(usesVHD ? "Moved Partition.vhd" : "Moved Partition.img")
        let initial = try await Task.detached { SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the detached source and its guest layout fixture") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[source] != nil
                && browser.rowsByURL[guest] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == guest }) else { throw Failure.invalid }
        let original = try await RawDiskImageLayout.inspect(row, excluding: [])
        guard let part = original.partitions.first(where: { !appleMap || $0.kind == .appleHFS }) else { throw Failure.invalid }
        let action = #selector(BrowserViewController.movePartitionInNewImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        func chooseSpace() async throws -> NSView {
            if foregroundVHD { try await wait("Focus the generated partition workspace") { window.isKeyWindow } }
            try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command), "Open the partition move review")
            try await wait("Choose where the partition will go") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
            }
            guard let content = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return content
        }
        let cancel = try await chooseSpace()
        guard let stop = find("Cancel", in: cancel) else { throw Failure.missingButton }
        stop.performClick(nil)
        try await wait("Cancel before creating an image") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(!FileManager.default.fileExists(atPath: output.path) && browser.lastRecoveryRecordID == nil, "Cancel published a move")
        browser.focusBrowserContent()
        let choose = try await chooseSpace()
        guard let next = find("Continue", in: choose) else { throw Failure.missingButton }
        next.performClick(nil)
        try await wait("Review the copy name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let create = find("Create", in: review)
        else { throw Failure.missingButton }
        try require(UIVerification.viewTree(from: review).compactMap({ $0 as? NSTextField })
            .contains { $0.stringValue == output.lastPathComponent }, "The published filename used the wrong container extension")
        create.performClick(nil)
        try await wait("Read back the moved partition") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let new = browser.displayedEntries.first(where: { $0.url == output }), let id = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let after = try await RawDiskImageLayout.inspect(new, excluding: [])
        let alignment: UInt64 = 1 << 20
        let start = fixedVHDX ? (part.bytes.upperBound + alignment - 1) / alignment * alignment : 68 * alignment
        let expected = start..<(start + UInt64(part.bytes.count))
        let scheme: RawDiskImageLayout.Scheme = if appleMap { .applePartitionMap } else if primaryMBR { .masterBootRecord } else { .guid }
        try require(after.scheme == original.scheme && after.scheme == scheme
            && after.fixedVHDIdentifier == original.fixedVHDIdentifier && after.diskGUID == original.diskGUID
            && after.logicalSectorBytes == original.logicalSectorBytes && (!fixedVHDX || after.logicalSectorBytes == 4_096),
            "The separate image changed the existing identifiers")
        guard let moved = after.partitions.first(where: { $0.id == part.id }) else { throw Failure.invalid }
        try require(after.partitions.count == (appleMap ? 4 : 1) && moved.bytes == expected,
            "The new image did not place the checked partition at its reviewed position")
        try require(moved.fat16BootRecord == part.fat16BootRecord && moved.guidEntry == part.guidEntry
            && moved.hfsVolumeHeader == part.hfsVolumeHeader && moved.ext4Superblock == part.ext4Superblock,
            "The move changed the partition details")
        if appleMap {
            try require(after.partitions.contains { $0.kind == .freeSpace && $0.bytes == part.bytes },
                "The map did not retain the old extent as free space")
        }
        let exact = try await Task.detached {
            let raw = try Data(contentsOf: source, options: .mappedIfSafe)
            guard SHA256.hash(data: raw) == initial else { return false }
            if usesVHD {
                let edited = try Data(contentsOf: output, options: .mappedIfSafe)
                return edited.count == raw.count && edited.suffix(512) == raw.suffix(512)
            }
            if readOnlyDMG || fixedVHDX {
                let edited = try Data(contentsOf: output, options: .mappedIfSafe)
                let sourceGuest = fixedVHDX ? try Data(contentsOf: guest, options: .mappedIfSafe) : raw
                let originalRange = Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound)
                let destinationRange = Int(expected.lowerBound)..<Int(expected.upperBound)
                return edited.count == Int(original.byteCount) && edited[originalRange].allSatisfy { $0 == 0 }
                    && edited[destinationRange] == sourceGuest[originalRange]
            }
            return true
        }.value
        try require(exact, "The original container changed")
        let cold = usesVHD ? engine : RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path), "Undo the separate copy")
        if readOnlyDMG {
            guard let sourceRow = browser.displayedEntries.first(where: { $0.url == source }) else { throw Failure.invalid }
            let reviewed = try await RawDiskImageLayout.inspectPartitionMove(sourceRow, excluding: [])
            try await Task.detached {
                let file = try FileHandle(forUpdating: source)
                defer { try? file.close() }
                try file.seek(toOffset: part.bytes.upperBound - 512)
                try file.write(contentsOf: Data([0x78]))
                try file.synchronize()
            }.value
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let changed = rows.first(where: { $0.url == source }) else { throw Failure.invalid }
            let selection = try await fixture.observeSelection([directory, source], preventingMaterialization: true)
            let stale = try await reviewed.prepareCopy(of: changed, partition: part.id, to: expected, named: "Stale Move.img",
                observing: selection, excluding: [], using: fixture)
            let refused = await fixture.performReceivedFile(stale)
            try require(refused.result.items.contains { $0.status == .failed(.sourceChanged) }
                && !FileManager.default.fileExists(atPath: stale.destination.path), "A stale guest digest reached publication")
        }
    }

    static func verifyFormatStandaloneVolume(in browser: BrowserViewController, root: URL, scenario: FocusedCase) async throws {
        typealias Container = RawDiskImageLayout.StandaloneVolumeFormatting.Container
        let fromNTFS = scenario == .diskImageFormatNTFSVolume
        let fromDMG = scenario == .diskImageFormatDMGVolume
        let zeroFilled = scenario == .diskImageFormatZeroFilledRaw || scenario == .diskImageFormatZeroFilledVHD
        let alternative: Container? = switch scenario {
        case .diskImageFormatVHDVolume, .diskImageFormatZeroFilledVHD: .vhd
        case .diskImageFormatVHDXVolume, .diskImageFormatFixedVHDXOutput: .vhdx
        case .diskImageFormatQCOW2Output: .qcow2
        default: nil
        }
        let container = scenario == .diskImageFormatVHDXVolume ? nil : alternative
        let sector: BlankDiskImageOptions.LogicalSectorSize = scenario == .diskImageFormatFixedVHDXOutput ? .fourKiB : .bytes512
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let raw = directory.appendingPathComponent(alternative == .vhd ? "Original.vhd" : "Original.img")
        let source: URL
        if fromNTFS {
            try await Task.detached { try DriveStorageStatusVerification.writeGeneratedNTFSImage(to: raw, forStandaloneFormatting: true) }.value
            source = raw
        } else if scenario == .diskImageFormatZeroFilledRaw {
            try await Task.detached {
                try Data().write(to: raw, options: .withoutOverwriting)
                let file = try FileHandle(forUpdating: raw)
                try file.truncate(atOffset: 64 << 20)
                try file.close()
            }.value
            source = raw
        } else {
            let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("volume-format-fixture"))
            guard let size = BlankDiskImageOptions.Size(rawValue: 64) else { throw Failure.invalid }
            let observed = try await fixture.observeSelection([directory], preventingMaterialization: true)
            let originalPlan = try await fixture.prepareBlankDiskImage(.init(layout: zeroFilled ? .guid : .volumeExFAT,
                size: size, volumeLabel: "Previous",
                logicalSectorSize: sector),
                named: raw.lastPathComponent, in: directory, observing: observed, chosenCloudRoots: [])
            let created = await fixture.performReceivedFile(originalPlan)
            try require(created.result.disposition == .succeeded, "Create the generated standalone volume")
            if scenario == .diskImageFormatZeroFilledVHD {
                try await Task.detached {
                    let file = try FileHandle(forUpdating: raw)
                    defer { try? file.close() }
                    let length = try file.seekToEnd(), guestBytes: UInt64 = 64 << 20
                    guard length == guestBytes + 512 else { throw Failure.invalid }
                    try file.seek(toOffset: guestBytes)
                    guard let footer = try file.read(upToCount: 512), footer.count == 512,
                          footer.starts(with: "conectix".utf8) else { throw Failure.invalid }
                    try file.truncate(atOffset: 0)
                    try file.seek(toOffset: guestBytes)
                    try file.write(contentsOf: footer)
                    try file.synchronize()
                }.value
            }
            if fromDMG || alternative == .vhdx || alternative == .qcow2 {
                let entries = try await browser.fileSystem.boundedEntries(in: directory, within: directory).entries
                guard let row = entries.first(where: { $0.url == raw }) else { throw Failure.invalid }
                let observed = try await fixture.observeSelection([directory, raw], preventingMaterialization: true)
                let input: ReceivedFilePlan
                if fromDMG {
                    let conversion = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(row, excluding: [])
                    input = try await conversion.prepareCopy(of: row, named: "Original.dmg", observing: observed, excluding: [], using: fixture)
                } else if alternative == .qcow2 {
                    let conversion = try await QCOW2Conversion.inspect(row, excluding: [])
                    input = try await conversion.prepareCopy(of: row, named: "Original.qcow2", observing: observed, excluding: [], using: fixture)
                } else {
                    let conversion = try await VHDXDiskImage.inspectFixedCopy(row, excluding: [])
                    input = try await conversion.prepareCopy(of: row, named: "Original.vhdx", observing: observed, excluding: [], using: fixture)
                }
                try require(await fixture.performReceivedFile(input).result.disposition == .succeeded, "Create the checked container source")
                source = input.destination
            } else { source = raw }
        }
        let output = directory.appendingPathComponent((zeroFilled ? "Formatted Volume." : "Reformatted Volume.") + (container?.rawValue ?? "img"))
        let original = try await Task.detached { SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the standalone format source") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[source] != nil
        }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        let action = #selector(BrowserViewController.formatVolumeInNewImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let creation = menu.item(withTitle: "New")?.submenu,
              let disk = menu.item(withTitle: "Disk Image")?.submenu,
              let format = disk.item(withTitle: "Format")?.submenu,
              let item = BrowserMenus.commandItem(action, in: format) else { throw Failure.missingButton }
        try require(disk.items.map(\.title) == ["Partitions", "Format", "Resize", "Convert", "Repair"]
            && BrowserMenus.commandItem(#selector(BrowserViewController.createBlankDiskImage(_:)), in: creation) != nil
            && BrowserMenus.commandItem(action, in: creation) == nil,
            "Keep new images and tools for existing images in their own File sections")
        func review() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Review a standalone format")
            try await wait("The standalone format review is shown") {
                find("Continue", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel retires the standalone format review") { browser.operationPreparationTask == nil }
        try require(!FileManager.default.fileExists(atPath: output.path) && browser.lastRecoveryRecordID == nil,
            "Cancel created a standalone image")
        browser.focusBrowserContent()
        let view = try await review(), controls = UIVerification.viewTree(from: view)
        guard let formats = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "New volume format" }),
              let label = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "New volume name" }),
              let advance = find("Continue", in: view) else { throw Failure.missingButton }
        let selected = BlankDiskImageOptions.PartitionFormat.apfsCaseSensitive
        let reportedSource = zeroFilled ? "zero-filled raw" : fromNTFS ? "NTFS" : "exFAT"
        let sourceDetail = if zeroFilled { "zero-filled \(alternative?.rawValue.uppercased() ?? "raw") image" }
            else if fromDMG { "\(reportedSource) volume in the selected read-only DMG" }
            else if let alternative { "\(reportedSource) volume in the selected \(alternative.rawValue.uppercased())" }
            else { "\(reportedSource) image" }
        try require(controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(sourceDetail) }
            && (fromNTFS || zeroFilled || formats.titleOfSelectedItem == reportedSource) && formats.itemTitles.contains(selected.rawValue),
            "The standalone review did not show the recognized source and available APFS choice")
        formats.selectItem(withTitle: selected.rawValue)
        if let action = formats.action { _ = NSApp.sendAction(action, to: formats.target, from: formats) }
        label.stringValue = "New Volume"
        label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
        if let alternative {
            let title = alternative == .qcow2 ? "Save as QCOW2" : "Save as a \(alternative.title)"
            guard let keep = find(title, in: view) else { throw Failure.missingButton }
            try require(keep.state == .off, "Raw should be the initial output")
            if container != nil {
                keep.performClick(nil)
                try require(keep.state == .on, "The checkbox did not select the independent container")
            }
        }
        if fromDMG {
            try require(find("Save as a Read-Only DMG", in: view) == nil, "A read-only DMG can only supply the source capacity")
        }
        if alternative == .vhdx {
            try enterAPFSPartitionAllocation(in: controls.compactMap { $0 as? NSTextField }, capacityMiB: 64, advance: advance)
        }
        try require(advance.isEnabled, "The new volume name was refused")
        advance.performClick(nil)
        try await wait("Name the separate standalone image") {
            find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
        }
        guard let create = find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) else { throw Failure.missingButton }
        create.performClick(nil)
        try await wait("Publish the separate standalone image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.rowsByURL[output] != nil && browser.lastRecoveryRecordID != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }),
              let record = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let result: RawDiskImageLayout
        if container == .vhdx {
            guard let input = browser.displayedEntries.first(where: { $0.url == source }) else { throw Failure.invalid }
            let former = try await VHDXDiskImage.inspect(input, excluding: [])
            let new = try await VHDXDiskImage.inspect(row, excluding: [])
            try require(new.allocation == .fixed && new.diskID != former.diskID
                && new.logicalSectorBytes == UInt32(sector.rawValue) && new.capacity == former.capacity,
                "The new fixed VHDX did not preserve its logical geometry with a separate identity")
            result = try await new.inspectGuestLayout(row, excluding: [])
        } else { result = try await RawDiskImageLayout.inspect(row, excluding: []) }
        let volume = result.partitions.first?.apfsHeader?.volumes?.first
        let expected: RawDiskImageLayout.ImageFormat = if container == .vhd { .fixedVHD }
            else if container == .qcow2 { .qcow2 } else { .raw }
        try require(result.scheme == .volumeOnly && result.imageFormat == expected
            && result.byteCount == 64 << 20 && volume?.name == "New Volume"
            && volume?.caseSensitive == true && volume?.reportedFiles == 0, "The standalone image did not contain the chosen empty APFS volume")
        if alternative == .vhdx { try require(volume?.space?.reserveBytes == 16 << 20 && volume?.space?.quotaBytes == 48 << 20,
            "The standalone image lost the checked APFS reserve or quota") }
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undone = await cold.undo(recordID: record)
        let preserved = try await Task.detached {
            let digest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
            return !FileManager.default.fileExists(atPath: output.path) && digest == original
        }.value
        try require(undone.result.disposition == .succeeded && preserved, "Cold Undo did not remove only the new image")
    }

    private static func enterAPFSPartitionAllocation(in fields: [NSTextField], capacityMiB: Int, advance: NSButton) throws {
        guard let reserve = fields.first(where: { $0.accessibilityLabel() == "APFS reserve in MiB" }),
              let quota = fields.first(where: { $0.accessibilityLabel() == "APFS quota in MiB" }),
              !reserve.isHiddenOrHasHiddenAncestor, !quota.isHiddenOrHasHiddenAncestor else { throw Failure.missingButton }
        func change(reserve amount: String, quota maximum: String) {
            reserve.stringValue = amount
            quota.stringValue = maximum
            quota.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: quota))
        }
        change(reserve: "50", quota: "48")
        try require(!advance.isEnabled, "The APFS partition accepted a reserve above its quota")
        change(reserve: "16", quota: String(capacityMiB + 1))
        try require(!advance.isEnabled, "The APFS partition accepted a quota larger than its extent")
        change(reserve: "16", quota: "48")
        try require(advance.isEnabled, "The APFS partition refused a valid allocation")
    }

    static func verifyEditPartitionInImage(in browser: BrowserViewController, root: URL, edit: GeneratedPartitionEdit,
        appleMap: Bool = false, nonMiBVolume: Bool = false, formatAPFS: Bool = false, fourKiB: Bool = false,
        fixedVHD: Bool = false, fixedVHDX: Bool = false, qcow2: Bool = false, unformatted: Bool = false,
        readOnlyDMG: Bool = false) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("disk-format-fixture"))
        let observed = try await fixture.observeSelection([directory], preventingMaterialization: true)
        guard let size = BlankDiskImageOptions.Size(rawValue: appleMap ? 96 : 160), let engine = browser.recoverableFileOperations else {
            throw Failure.invalid
        }
        let options: BlankDiskImageOptions = if appleMap {
            .init(layout: .appleMapHFSPlus, size: size, volumeLabel: "Classic", trailingUnallocatedMiB: 16)
        } else if fourKiB {
            .init(layout: .guidExFAT, size: size, volumeLabel: "Previous", trailingUnallocatedMiB: 94, logicalSectorSize: .fourKiB)
        } else {
            .init(layout: .guidExFATAndFAT32, size: size, volumeLabel: "Previous", secondVolumeLabel: "Stays",
                firstVolumeSizeMiB: 64)
        }
        let plan = try await fixture.prepareBlankDiskImage(options, named: fixedVHD ? "Original.vhd" : "Original.img", in: directory,
            observing: observed, chosenCloudRoots: [])
        let created = await fixture.performReceivedFile(plan)
        try require(created.result.disposition == .succeeded, "Create the generated reformat source")
        let raw = plan.destination
        let outputName: String = switch edit {
        case .format: fixedVHD ? "Reformatted Image.vhd" : "Reformatted Image.img"
        case .remove: fixedVHD ? "Image with Unallocated Space.vhd" : "Image with Unallocated Space.img"
        case .rename: fixedVHD ? "Renamed Partition Image.vhd" : "Renamed Partition Image.img"
        }
        let output = directory.appendingPathComponent(outputName)
        let sentinel = Data("Generated bytes from the old partition".utf8)
        let oldOffset: UInt64 = (nonMiBVolume ? 75 : 11) << 20
        try await Task.detached {
            let file = try FileHandle(forUpdating: raw)
            defer { try? file.close() }
            if unformatted {
                try file.seek(toOffset: 1 << 20)
                let zeroes = Data(count: 1 << 20)
                for _ in 0..<64 { try file.write(contentsOf: zeroes) }
            } else {
                try file.seek(toOffset: oldOffset)
                try file.write(contentsOf: sentinel)
            }
            try file.synchronize()
        }.value
        let source: URL
        let wrappedFormat = fixedVHDX ? "VHDX" : qcow2 ? "QCOW2" : readOnlyDMG ? "DMG" : nil
        if fixedVHDX {
            source = try await makeFixedVHDX(from: raw, using: fixture)
        } else if qcow2 {
            source = try await makeQCOW2(from: raw, using: fixture)
        } else if readOnlyDMG {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let image = rows.first(where: { $0.url == raw }) else { throw Failure.invalid }
            let conversion = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(image, excluding: [])
            let selection = try await fixture.observeSelection([directory, raw], preventingMaterialization: true)
            let wrapped = try await conversion.prepareCopy(of: image, named: "Original.dmg", observing: selection,
                excluding: [], using: fixture)
            let result = await fixture.performReceivedFile(wrapped)
            try require(result.result.disposition == .succeeded, "Create the generated checksummed DMG source")
            source = wrapped.destination
        } else { source = raw }
        let initialDigest = try await Task.detached {
            return SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe))
        }.value
        browser.loadLocation()
        try await wait("List the checked original disk image") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[source] != nil
        }
        guard let sourceRow = browser.displayedEntries.first(where: { $0.url == source }) else { throw Failure.invalid }
        let original: RawDiskImageLayout
        if fixedVHDX {
            let container = try await VHDXDiskImage.inspect(sourceRow, excluding: [])
            original = try await container.inspectGuestLayout(sourceRow, excluding: [])
        } else if qcow2 {
            guard let rawRow = browser.displayedEntries.first(where: { $0.url == raw }) else { throw Failure.invalid }
            original = try await RawDiskImageLayout.inspect(rawRow, excluding: [])
        } else { original = try await RawDiskImageLayout.inspect(sourceRow, excluding: []) }
        let editable = appleMap ? original.partitions.first { $0.kind == .appleHFS }
            : nonMiBVolume ? original.partitions.last : original.partitions.first
        guard let previous = editable, appleMap || previous.guidEntry != nil else { throw Failure.invalid }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        if let wrappedFormat {
            try require(browser.canRemovePartitionInImage
                && browser.canAddPartitionToImage && browser.canFormatPartitionInImage,
                "The \(wrappedFormat) actions did not match the checked container scope")
        }
        let command: Selector = switch edit {
        case .format: #selector(BrowserViewController.formatPartitionInNewImage(_:))
        case .remove: #selector(BrowserViewController.removePartitionInNewImage(_:))
        case .rename: #selector(BrowserViewController.renamePartitionInNewImage(_:))
        }
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        func review() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item), "Review the partition edit in a new image")
            try await wait("Show the selected partition") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the format review") { browser.operationPreparationTask == nil }
        try require(!FileManager.default.fileExists(atPath: output.path) && browser.lastRecoveryRecordID == nil,
            "Cancelling the format published an image")
        browser.focusBrowserContent()
        let view = try await review(), controls = UIVerification.viewTree(from: view)
        let menus = controls.compactMap { $0 as? NSPopUpButton }
        guard let parts = menus.first(where: { $0.accessibilityLabel() == "Partition in the original image" }),
              let advance = find("Continue", in: view) else { throw Failure.missingButton }
        let displayedPartition = appleMap ? "Partition 2" : edit == .rename ? "Partition 1 · Previous" : "Partition 1 · Previous · 64 MiB at 1 MiB"
        let expected = unformatted ? "Partition 1 · Previous · Unformatted · 64 MiB at 1 MiB" : displayedPartition
        try require(parts.itemTitles.first?.contains(expected) == true,
            "The review showed the wrong partition geometry")
        let partitionName = appleMap ? "Design Archive" : "Design Archive 🧭"
        if edit == .format {
            guard let formats = menus.first(where: { $0.accessibilityLabel() == "New volume format" }),
                  let label = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "New volume name" })
            else { throw Failure.missingButton }
            let choices: [BlankDiskImageOptions.PartitionFormat] = if appleMap { [.hfsPlus, .hfsX] }
                else if fourKiB { [.exFAT, .hfsPlus, .hfsX, .ext4, .apfs, .apfsCaseSensitive] }
                else { BlankDiskImageOptions.PartitionFormat.allCases }
            try require(formats.itemTitles == choices.map(\.rawValue),
                "The review showed the wrong format choices")
            let formatter: BlankDiskImageOptions.PartitionFormat = if formatAPFS { .apfsCaseSensitive } else if appleMap { .hfsX } else { .ext4 }
            formats.selectItem(withTitle: formatter.rawValue)
            if nonMiBVolume {
                guard let apply = parts.action, parts.numberOfItems == 2 else { throw Failure.missingButton }
                parts.selectItem(at: 1)
                NSApp.sendAction(apply, to: parts.target, from: parts)
                let capacity = (previous.bytes.upperBound - previous.bytes.lowerBound).formatted() + " bytes"
                try require(parts.titleOfSelectedItem?.contains(capacity) == true
                    && formats.itemTitles == ["exFAT", "FAT32", "FAT16"],
                    "The selected partition did not replace incompatible formats with exact-extent choices")
                formats.selectItem(withTitle: "exFAT")
            }
            label.stringValue = "New Volume"
            label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
            if formatAPFS {
                try require(formats.sendAction(formats.action, to: formats.target), "The APFS options did not update")
                view.layoutSubtreeIfNeeded()
                try enterAPFSPartitionAllocation(in: UIVerification.viewTree(from: view).compactMap { $0 as? NSTextField },
                    capacityMiB: Int(UInt64(previous.bytes.count) >> 20), advance: advance)
            }
        } else if edit == .rename {
            guard let label = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "New partition name" })
            else { throw Failure.missingButton }
            try require(!advance.isEnabled, "The empty new partition name was accepted")
            label.stringValue = appleMap ? "Classic" : "Previous"
            label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
            try require(!advance.isEnabled, "The same partition name was accepted")
            label.stringValue = partitionName
            label.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: label))
        }
        try require(advance.isEnabled, "The partition review could not continue")
        advance.performClick(nil)
        try await wait("Review the reformatted image name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let publish = find("Create", in: review) else { throw Failure.missingButton }
        if fixedVHD || wrappedFormat != nil {
            let fields = UIVerification.viewTree(from: review).compactMap { $0 as? NSTextField }
            let detail = wrappedFormat.map { "a raw image with the original \($0)" } ?? "fixed VHD footer"
            try require(fields.contains(where: { $0.stringValue.contains(detail) }), "Identify the checked wrapper and output")
            guard let name = fields.first(where: { $0.accessibilityLabel() == "Full name, including extension" })
            else { throw Failure.missingButton }
            for value in [fixedVHD ? "Wrong.img" : "Wrong.\(source.pathExtension)", outputName] {
                name.stringValue = value
                name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
                try require(publish.isEnabled == (value == outputName), "Keep the reviewed VHD extension")
            }
        }
        publish.performClick(nil)
        try await wait("Publish the detached reformatted image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.rowsByURL[output] != nil && browser.lastRecoveryRecordID != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID else {
            throw Failure.invalid
        }
        let result = try await RawDiskImageLayout.inspect(row, excluding: [])
        try require(result.scheme == original.scheme && result.diskGUID == original.diskGUID
            && result.imageFormat == (readOnlyDMG ? .raw : original.imageFormat) && result.fixedVHDIdentifier == original.fixedVHDIdentifier
            && result.logicalSectorBytes == original.logicalSectorBytes && (!fourKiB || result.logicalSectorBytes == 4_096)
            && result.partitions.filter { $0.id != previous.id } == original.partitions.filter { $0.id != previous.id },
            "The edit changed the wrong partition")
        if edit == .remove {
            if appleMap {
                let free = result.partitions.first { $0.id == previous.id }
                try require(free?.kind == .freeSpace && free?.bytes == previous.bytes, "The reviewed Apple map slot did not become free")
            } else {
                try require(!result.partitions.contains { $0.id == previous.id } && result.guidUnallocatedRanges?.contains {
                    $0.lowerBound <= previous.bytes.lowerBound && $0.upperBound >= previous.bytes.upperBound
                } == true, "The removed partition did not become unallocated")
            }
        } else {
            guard let updated = result.partitions.first(where: { $0.id == previous.id }) else { throw Failure.invalid }
            let changed = if edit == .rename {
                appleMap ? updated == previous : updated.guidEntry?.name == partitionName && updated.guidEntry?.type == previous.guidEntry?.type
                    && updated.exFATBootRecord == previous.exFATBootRecord
            } else if appleMap { updated.hfsVolumeHeader?.catalogComparison == .caseSensitive }
            else if nonMiBVolume { updated.exFATBootRecord?.rootMetadata?.volumeLabel == "New Volume" }
            else if formatAPFS {
                updated.kind == .apfs && updated.apfsHeader?.volumes?.count == 1
                    && updated.apfsHeader?.volumes?.first.map {
                        $0.name == "New Volume" && $0.caseSensitive == true && $0.encryptionFlags == .unencrypted
                            && $0.reportedFiles == 0 && $0.space?.reserveBytes == 16 << 20 && $0.space?.quotaBytes == 48 << 20
                    } == true
            }
            else { updated.ext4Superblock?.volumeLabel == "New Volume" }
            try require(updated.guidEntry?.identity == previous.guidEntry?.identity && updated.bytes == previous.bytes && changed,
                "The new volume did not match the review")
        }
        let preserved = try await Task.detached {
            let retained = try Data(contentsOf: source, options: .mappedIfSafe)
            let before = wrappedFormat != nil ? try Data(contentsOf: raw, options: .mappedIfSafe) : retained
            let after = try Data(contentsOf: output, options: .mappedIfSafe)
            let old = Int(oldOffset)..<(Int(oldOffset) + sentinel.count)
            let mapTail = appleMap ? 0 : 16_384 + (fourKiB ? 4_096 : 512)
            let guestEnd = Int(original.byteCount)
            let tail = Int(previous.bytes.upperBound)..<(guestEnd - mapTail)
            if edit == .rename {
                if appleMap {
                    let start = previous.id * 512 + 16
                    let field = start..<(start + 32)
                    return SHA256.hash(data: retained) == initialDigest && before.count == after.count
                        && before[..<field.lowerBound] == after[..<field.lowerBound]
                        && before[field.upperBound...] == after[field.upperBound...]
                        && after[field].prefix(while: { $0 != 0 }).elementsEqual(partitionName.utf8)
                }
                let sector = fourKiB ? 4_096 : 512
                let preserved = (2 * sector + 16_384)..<(guestEnd - mapTail)
                return SHA256.hash(data: retained) == initialDigest && before.count == after.count && before[..<sector] == after[..<sector]
                    && before[preserved] == after[preserved]
                    && before.suffix(from: guestEnd) == after.suffix(from: guestEnd)
            }
            let cleared = edit == .remove ? Int(previous.bytes.lowerBound)..<Int(previous.bytes.upperBound) : old
            let mapFront = 16_384 + 2 * (fourKiB ? 4_096 : 512)
            let preceding = mapFront..<Int(previous.bytes.lowerBound)
            let replaced: Bool
            if unformatted && edit == .remove {
                replaced = before[cleared].allSatisfy { $0 == 0 } && before[cleared] == after[cleared]
            } else if unformatted {
                let header = Int(previous.bytes.lowerBound)..<(Int(previous.bytes.lowerBound) + 4_096)
                replaced = before[header].allSatisfy { $0 == 0 } && before[header] != after[header]
            } else {
                replaced = before[old] == sentinel && (formatAPFS ? after[cleared] != sentinel : after[cleared].allSatisfy { $0 == 0 })
            }
            return SHA256.hash(data: retained) == initialDigest && replaced
                && before[tail] == after[tail]
                && before.suffix(from: guestEnd) == after.suffix(from: guestEnd)
                && (!(nonMiBVolume || fourKiB) || before[preceding] == after[preceding])
        }.value
        try require(preserved, "The copy did not clear the old bytes while preserving the original and neighboring volume")
        if appleMap && edit == .remove {
            try await verifyReuseOfAppleMapSlot(in: browser, from: row, part: previous, layout: result, priorRecord: record, engine: engine)
        }
        let undoEngine = formatAPFS || wrappedFormat != nil
            ? RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")) : engine
        let undone = await undoEngine.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo failed to remove the new image")
        if readOnlyDMG, edit == .remove || edit == .rename {
            let prepare: (FileEntry, FileOperationSelection) async throws -> ReceivedFilePlan
            if edit == .rename {
                let reviewed = try await RawDiskImageLayout.inspectPartitionNames(sourceRow, excluding: [])
                prepare = { row, selection in
                    try await reviewed.prepareCopy(of: row, partition: previous.id, label: partitionName, named: "Stale DMG Edit.img",
                        observing: selection, excluding: [], using: fixture)
                }
            } else {
                let reviewed = try await RawDiskImageLayout.inspectEditablePartitions(sourceRow, excluding: [])
                prepare = { row, selection in
                    try await reviewed.prepareCopyRemoving(previous.id, from: row, named: "Stale DMG Edit.img",
                        observing: selection, excluding: [], using: fixture)
                }
            }
            try await Task.detached {
                let file = try FileHandle(forUpdating: source)
                defer { try? file.close() }
                try file.seek(toOffset: oldOffset)
                try file.write(contentsOf: Data([0x78]))
                try file.synchronize()
            }.value
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let changed = rows.first(where: { $0.url == source }) else { throw Failure.invalid }
            let selection = try await fixture.observeSelection([directory, source], preventingMaterialization: true)
            let stale = try await prepare(changed, selection)
            let refused = await fixture.performReceivedFile(stale)
            try require(refused.result.items.contains { $0.status == .failed(.sourceChanged) }
                && !FileManager.default.fileExists(atPath: stale.destination.path),
                "Editing the DMG skipped part of the original guest digest")
        }
    }

    private static func verifyReuseOfAppleMapSlot(in browser: BrowserViewController, from source: FileEntry,
        part: RawDiskImageLayout.Partition, layout: RawDiskImageLayout, priorRecord: UUID, engine: RecoverableFileOperations) async throws {
        let output = source.url.deletingLastPathComponent().appendingPathComponent("Partitioned Image.img")
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source.url])
        let action = #selector(BrowserViewController.addPartitionToImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        func review() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Start checked Apple map slot review")
            try await wait("Review the whole Apple map range") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel checked Apple map slot reuse") { browser.operationPreparationTask == nil }
        try require(browser.lastRecoveryRecordID == priorRecord && !FileManager.default.fileExists(atPath: output.path),
            "Cancel left a second Apple map image")
        browser.focusBrowserContent()
        let view = try await review(), controls = UIVerification.viewTree(from: view)
        let fields = controls.compactMap { $0 as? NSTextField }
        guard let name = fields.first(where: { $0.accessibilityLabel() == "Volume name" }),
              let formats = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Volume format" }),
              let advance = find("Continue", in: view) else { throw Failure.missingButton }
        try require(fields.allSatisfy { $0.accessibilityLabel() != "Partition size (MiB)" }
            && formats.itemTitles == [BlankDiskImageOptions.PartitionFormat.hfsPlus, .hfsX].map(\.rawValue),
            "The review offered an editable size or unsupported format for the fixed Apple map range")
        name.stringValue = "Reclaimed"
        name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
        formats.selectItem(withTitle: BlankDiskImageOptions.PartitionFormat.hfsX.rawValue)
        try require(formats.sendAction(formats.action, to: formats.target) && advance.isEnabled, "Choose HFSX for the full free slot")
        advance.performClick(nil)
        try await wait("Review the separate reclaimed image") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let publish = find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) else { throw Failure.missingButton }
        publish.performClick(nil)
        try await wait("Publish the reclaimed Apple map partition") {
            browser.operationTask == nil && browser.operationPreparationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != priorRecord && browser.rowsByURL[output] != nil
        }
        guard let current = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let checked = try await RawDiskImageLayout.inspect(current, excluding: [])
        let recreated = checked.partitions.first { $0.id == part.id }
        try require(checked.scheme == .applePartitionMap && recreated?.bytes == part.bytes && recreated?.hfsVolumeHeader?.catalogComparison == .caseSensitive
            && checked.partitions.filter { $0.id != part.id } == layout.partitions.filter { $0.id != part.id },
            "Reclaiming the slot changed its geometry or another entry")
        let undone = await engine.undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo could not remove the separate reclaimed image")
    }

    static func verifyFATImageEdit(in browser: BrowserViewController, root: URL, renaming: Bool, legacyFAT: Bool,
                                           reconstructingMain: Bool, fourKiB: Bool = false, fixedVHD: Bool = false,
                                           fixedVHDX: Bool = false, readOnlyDMG: Bool = false) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let guest = directory.appendingPathComponent(fixedVHD ? "Original.vhd" : "Original.img")
        let wrapper = fixedVHDX ? "VHDX" : readOnlyDMG ? "DMG" : nil
        let original = wrapper.map { directory.appendingPathComponent("Original.\($0.lowercased())") } ?? guest
        let output = directory.appendingPathComponent(legacyFAT ? "Renamed FAT Image.img"
            : renaming ? (fixedVHD ? "Renamed exFAT Image.vhd" : "Renamed exFAT Image.img") : "Rebuilt exFAT Image.img")
        let member = directory.appendingPathComponent("check.txt")
        try Data("Generated FAT data before image edit.\n".utf8).write(to: member, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        let rows = try await fs.boundedEntries(in: directory, within: directory).entries
        let sector = fourKiB ? 4_096 : 512
        let imageMiB = fourKiB ? (legacyFAT ? 259 : 66) : 64
        guard let row = rows.first(where: { $0.url == member }), let size = BlankDiskImageOptions.Size(rawValue: imageMiB),
              browser.recoverableFileOperations != nil else { throw Failure.invalid }
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("fat-image-edit-fixture"))
        let selected = try await fixture.observeSelection([directory, member], preventingMaterialization: true)
        let initialName = legacyFAT ? "FAT CHECK" : "EXFAT CHECK"
        let source = try await fixture.prepareBlankDiskImage(.init(layout: legacyFAT ? .guidFAT32 : .guidExFAT, size: size,
            volumeLabel: initialName, logicalSectorSize: fourKiB ? .fourKiB : .bytes512),
            named: guest.lastPathComponent, in: directory, observing: selected, including: [row], chosenCloudRoots: [])
        let created = await fixture.performReceivedFile(source)
        try require(created.result.disposition == .succeeded, "Create the populated FAT image")
        let images = try await fs.boundedEntries(in: directory, within: directory).entries
        guard let image = images.first(where: { $0.url == guest }) else { throw Failure.invalid }
        let pristine = try await RawDiskImageLayout.inspect(image, excluding: [])
        let wrapperDigest: SHA256.Digest?
        if let wrapper {
            let selected = try await fixture.observeSelection([directory, guest], preventingMaterialization: true)
            let plan: ReceivedFilePlan
            if fixedVHDX {
                let offer = try await VHDXDiskImage.inspectFixedCopy(image, excluding: [])
                plan = try await offer.prepareCopy(of: image, named: original.lastPathComponent,
                    observing: selected, excluding: [], using: fixture)
            } else {
                let offer = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(image, excluding: [])
                plan = try await offer.prepareCopy(of: image, named: original.lastPathComponent,
                    observing: selected, excluding: [], using: fixture)
            }
            let wrapped = await fixture.performReceivedFile(plan)
            try require(wrapped.result.disposition == .succeeded, "Create the generated \(wrapper) fixture")
            wrapperDigest = try await Task.detached { try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) }.value
        } else { wrapperDigest = nil }
        guard let partition = pristine.partitions.first else { throw Failure.invalid }
        let enteredName = legacyFAT ? "new fat" : "Dépôt 🧭"
        let volumeName = legacyFAT ? "NEW FAT" : enteredName
        let witness = try await Task.detached { () throws -> (hash: SHA256.Digest, edits: [(range: Range<Int>, bytes: Data)]) in
            let start = Int(partition.bytes.lowerBound)
            if renaming {
                let data = try Data(contentsOf: guest, options: .mappedIfSafe)
                func word<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> Int {
                    data.withUnsafeBytes { Int(T(littleEndian: $0.loadUnaligned(fromByteOffset: start + offset, as: type))) }
                }
                if legacyFAT {
                    let cluster = sector * Int(data[start + 13]), root = word(44, as: UInt32.self)
                    let directory = start + (word(14, as: UInt16.self) + 2 * word(36, as: UInt32.self)) * sector + (root - 2) * cluster
                    guard let slot = stride(from: directory, to: directory + cluster, by: 32)
                        .first(where: { data[$0 + 11] == 0x08 }) else { throw Failure.invalid }
                    let boot = start + 71, backup = boot + word(50, as: UInt16.self) * sector
                    let newBytes = Data("NEW FAT    ".utf8)
                    return (SHA256.hash(data: data), [boot, backup, slot].sorted().map { ($0..<($0 + 11), newBytes) })
                }
                let cluster = sector << Int(data[start + 109])
                let directory = start + word(88, as: UInt32.self) * sector + (word(96, as: UInt32.self) - 2) * cluster
                guard let slot = stride(from: directory, to: directory + cluster, by: 32).first(where: { data[$0] == 0x83 }) else {
                    throw Failure.invalid
                }
                var label: [UInt8] = [0x83, UInt8(volumeName.utf16.count)]
                for unit in volumeName.utf16 { withUnsafeBytes(of: unit.littleEndian) { label.append(contentsOf: $0) } }
                label.append(contentsOf: repeatElement(0, count: 32 - label.count))
                return (SHA256.hash(data: data), [(slot..<(slot + 32), Data(label))])
            }
            let bytesPerRegion = 12 * sector
            let slot = reconstructingMain ? start : start + bytesPerRegion
            let surviving = reconstructingMain ? start + bytesPerRegion : start
            let file = try FileHandle(forUpdating: original)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(surviving))
            guard var expected = try file.read(upToCount: bytesPerRegion), expected.count == bytesPerRegion else { throw Failure.invalid }
            expected[112] = 0xff
            if reconstructingMain { expected[106] = 0x02 }
            try file.seek(toOffset: UInt64(slot))
            try file.write(contentsOf: Data(count: bytesPerRegion))
            try file.synchronize()
            return (try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)), [(slot..<(slot + bytesPerRegion), expected)])
        }.value
        browser.loadLocation()
        try await wait("List the generated image") { !browser.isLoading && browser.rowsByURL[original] != nil }
        let action = renaming ? #selector(BrowserViewController.renameVolumeInNewImage(_:))
            : #selector(BrowserViewController.rebuildExFATBootInNewImage(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        func review() async throws -> NSView {
            browser.focusBrowserContent()
            browser.renderFilePresentation(selection: [original])
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Open the checked image edit")
            if renaming {
                try await wait("Review the existing volume name") {
                    browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Continue", in: $0) != nil } == true
                }
                guard let entry = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
                      let advance = find("Continue", in: entry),
                      let field = UIVerification.viewTree(from: entry).compactMap({ $0 as? NSTextField })
                        .first(where: { $0.accessibilityLabel() == "Volume name" }) else { throw Failure.missingButton }
                try require(field.stringValue == initialName && !advance.isEnabled, "Display the exact volume name")
                field.stringValue = enteredName
                field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
                try require(advance.isEnabled, "The checked volume name was refused")
                advance.performClick(nil)
            }
            try await wait("Review the separate image name") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the image edit") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(browser.lastRecoveryRecordID == nil && !FileManager.default.fileExists(atPath: output.path),
            "Cancel left a generated output or record")
        let accepted = try await review()
        let text = UIVerification.viewTree(from: accepted).compactMap { ($0 as? NSTextField)?.stringValue }
        guard let create = find("Create", in: accepted) else { throw Failure.missingButton }
        try require(create.isEnabled && text.contains(output.lastPathComponent)
            && text.contains(where: { $0.contains(renaming ? volumeName : initialName) }),
            "The review did not identify the selected volume and separate image")
        if fixedVHD {
            try require(text.contains(where: { $0.contains("fixed VHD footer") }), "The sheet identifies the original VHD footer")
            guard let field = UIVerification.viewTree(from: accepted).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "Full name, including extension" }) else { throw Failure.missingButton }
            for name in ["Wrong.img", output.lastPathComponent] {
                field.stringValue = name
                field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
                try require(create.isEnabled == (name == output.lastPathComponent), "The fixed VHD edit requires the .vhd extension")
            }
        }
        if let wrapper {
            try require(text.contains(where: { $0.contains(wrapper) && $0.contains("raw image") }),
                "Separate raw image review must identify the unchanged source")
        }
        if reconstructingMain {
            try require(text.contains(where: { $0.contains("needs a filesystem check") || $0.contains("needing a filesystem check") }),
                "Review the restored main's needs-check flag")
        }
        create.performClick(nil)
        try await wait("Publish the separate image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let outputRow = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let repaired = try await RawDiskImageLayout.inspect(outputRow, excluding: [])
        try require(repaired.logicalSectorBytes == sector, "The volume edit changed the original logical sector size")
        if renaming {
            let checked = repaired.partitions.first
            let label = legacyFAT ? checked?.fat32BootRecord?.volumeLabel : checked?.exFATBootRecord?.rootMetadata?.volumeLabel
            try require(repaired.diskGUID == pristine.diskGUID && repaired.partitions.first?.guidEntry == partition.guidEntry
                && repaired.imageFormat == pristine.imageFormat && repaired.fixedVHDIdentifier == pristine.fixedVHDIdentifier
                && checked?.bytes == partition.bytes && label == volumeName,
                "The volume rename changed the map or did not retain the new name")
        } else if reconstructingMain {
            let checked = repaired.partitions.first
            try require(repaired.diskGUID == pristine.diskGUID && checked?.guidEntry == partition.guidEntry
                && checked?.bytes == partition.bytes && checked?.exFATBootRecord?.capacity == partition.exFATBootRecord?.capacity
                && checked?.exFATBootRecord?.markedDirty == true && checked?.exFATBootRecord?.rootMetadata == nil,
                "The rebuilt main did not preserve the checked geometry with the needs-check flag")
        } else {
            try require(repaired == pristine, "The restored boot region changed the volume or map")
        }
        let unchanged = try await Task.detached {
            if let wrapperDigest {
                guard try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) == wrapperDigest else { return false }
            }
            let before = try Data(contentsOf: guest, options: .mappedIfSafe), after = try Data(contentsOf: output, options: .mappedIfSafe)
            guard SHA256.hash(data: before) == witness.hash, before.count == after.count else { return false }
            var offset = 0
            for edit in witness.edits {
                guard before[offset..<edit.range.lowerBound] == after[offset..<edit.range.lowerBound],
                      after[edit.range].elementsEqual(edit.bytes) else { return false }
                offset = edit.range.upperBound
            }
            return before.suffix(from: offset) == after.suffix(from: offset)
        }.value
        try require(unchanged, "The image edit changed unrelated bytes")
        let undone = await RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")).undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo did not retire the rebuilt image")
    }

    enum ImageLabelFixture: String, Sendable {
        case ext4, hfsX = "HFSX", apfs = "APFS", ntfs = "NTFS"

        var label: String {
            switch self {
            case .ext4: "After Backup 123"
            case .hfsX: String(repeating: "A", count: 31)
            case .apfs: String(repeating: "A", count: 60) + "🧭"
            case .ntfs: "NTFS Archive 🧭"
            }
        }
    }

    enum LabelFixtureContainer: Sendable { case raw, fixedVHD, fixedVHDX, dmg }

    static func verifyImageLabel(in browser: BrowserViewController, root: URL, format: ImageLabelFixture,
                                         partitionedNTFS: Bool = false, partitionedAPFS: Bool = false,
                                         container: LabelFixtureContainer = .raw) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let original = directory.appendingPathComponent("Original.img")
        let readOnlyDMG = container == .dmg
        let suffix = container == .fixedVHD ? "vhd" : "img"
        let output = directory.appendingPathComponent("Renamed \(format.rawValue) Image.\(suffix)")
        let previousLabel: String
        if format == .ntfs {
            try await Task.detached {
                try DriveStorageStatusVerification.writeGeneratedNTFSImage(to: original, partitioned: partitionedNTFS,
                    forStandaloneFormatting: !partitionedNTFS)
            }.value
            previousLabel = "Generated NTFS"
        } else if format == .apfs {
            let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("volume-label-fixture"))
            let selected = try await fixture.observeSelection([directory], preventingMaterialization: true)
            let plan: ReceivedFilePlan
            if partitionedAPFS {
                guard let size = BlankDiskImageOptions.Size(rawValue: 144) else { throw Failure.invalid }
                let seed = try await fixture.prepareBlankDiskImage(.init(layout: .guidExFAT, size: size, volumeLabel: "Neighbor",
                    trailingUnallocatedMiB: 72, logicalSectorSize: readOnlyDMG || container == .fixedVHD ? .bytes512 : .fourKiB),
                    named: "Seed.img", in: directory,
                    observing: selected, chosenCloudRoots: [])
                try require(await fixture.performReceivedFile(seed).result.disposition == .succeeded, "Create the detached exFAT first partition")
                let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
                guard let row = entries.first(where: { $0.url == seed.destination }) else { throw Failure.invalid }
                let addition = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: [])
                guard let space = addition.spaces.first else { throw Failure.invalid }
                plan = try await addition.prepareCopy(of: row, in: space, format: .apfs, label: "Before", sizeMiB: 64,
                    named: original.lastPathComponent,
                    observing: fixture.observeSelection([directory, row.url], preventingMaterialization: true), excluding: [], using: fixture)
            } else {
                guard let size = BlankDiskImageOptions.Size(rawValue: 64) else { throw Failure.invalid }
                plan = try await RawDiskImageLayout.prepareNewAPFSVolume(.init(layout: .volumeAPFS, size: size, volumeLabel: "Before"),
                    named: original.lastPathComponent, in: directory, observing: selected, excluding: [], using: fixture)
            }
            let created = await fixture.performReceivedFile(plan)
            try require(created.result.disposition == .succeeded, "Create the detached APFS label fixture")
            previousLabel = "Before"
        } else {
            let hfs = format == .hfsX
            let layout: BlankDiskImageOptions.Layout = hfs ? .guidHFSX : .guidExt4
            let member = directory.appendingPathComponent("check.txt")
            try Data("Preserve the file in both images.\n".utf8).write(to: member, options: .withoutOverwriting)
            let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = entries.first(where: { $0.url == member }),
                  let size = BlankDiskImageOptions.Size(rawValue: hfs ? 66 : readOnlyDMG ? 144 : 400)
            else { throw Failure.invalid }
            let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("volume-label-fixture"))
            let selected = try await fixture.observeSelection([directory, member], preventingMaterialization: true)
            let plan = try await fixture.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "Before",
                logicalSectorSize: readOnlyDMG ? .bytes512 : .fourKiB), named: original.lastPathComponent, in: directory, observing: selected,
                including: [row], chosenCloudRoots: [])
            let created = await fixture.performReceivedFile(plan)
            try require(created.result.disposition == .succeeded, "Create the populated detached image")
            previousLabel = "Before"
        }
        let input: URL
        if container == .fixedVHD {
            let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = entries.first(where: { $0.url == original }) else { throw Failure.invalid }
            let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("volume-label-wrap-fixture"))
            let wrap = try await RawDiskImageLayout.inspectFixedVHDConversion(row, excluding: [])
            let plan = try await wrap.prepareCopy(of: row, named: "Original.vhd",
                observing: engine.observeSelection([directory, original], preventingMaterialization: true), excluding: [], using: engine)
            try require(await engine.performReceivedFile(plan).result.disposition == .succeeded, "Create the fixed VHD fixture")
            input = plan.destination
        } else if container == .fixedVHDX {
            let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = entries.first(where: { $0.url == original }) else { throw Failure.invalid }
            let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("volume-label-wrap-fixture"))
            let wrap = try await VHDXDiskImage.inspectFixedCopy(row, excluding: [])
            let plan = try await wrap.prepareCopy(of: row, named: "Original.vhdx",
                observing: engine.observeSelection([directory, original], preventingMaterialization: true), excluding: [], using: engine)
            try require(await engine.performReceivedFile(plan).result.disposition == .succeeded, "Wrap the detached two-partition guest")
            input = plan.destination
        } else if readOnlyDMG {
            let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            guard let row = entries.first(where: { $0.url == original }) else { throw Failure.invalid }
            let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("volume-label-wrap-fixture"))
            let wrap = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(row, excluding: [])
            let plan = try await wrap.prepareCopy(of: row, named: "Original.dmg",
                observing: engine.observeSelection([directory, original], preventingMaterialization: true), excluding: [], using: engine)
            try require(await engine.performReceivedFile(plan).result.disposition == .succeeded, "Wrap the checked data volume in a DMG")
            input = plan.destination
        } else { input = original }
        let sourceHash = try await Task.detached { try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the formatted image") { !browser.isLoading && browser.rowsByURL[input] != nil }
        let action = #selector(BrowserViewController.renameVolumeInNewImage(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [input])
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open the checked volume rename")
        if partitionedAPFS {
            try await wait("List the eligible exFAT and APFS volumes") {
                guard let content = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { return false }
                return UIVerification.viewTree(from: content).contains { ($0 as? NSTableView)?.numberOfRows == 2 }
            }
            guard let choices = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
                  let table = UIVerification.viewTree(from: choices).compactMap({ $0 as? NSTableView }).first,
                  let select = find("Continue", in: choices) else { throw Failure.missingButton }
            table.selectRowIndexes(.init(integer: 1), byExtendingSelection: false)
            select.performClick(nil)
        }
        try await wait("Show the current name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { content in
                UIVerification.viewTree(from: content).contains { ($0 as? NSTextField)?.accessibilityLabel() == "Volume name" }
            } == true
        }
        guard let entry = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let advance = find("Continue", in: entry),
              let field = UIVerification.viewTree(from: entry).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "Volume name" }) else { throw Failure.missingButton }
        try require(field.stringValue == previousLabel && !advance.isEnabled, "Start with the exact original label")
        func enter(_ label: String) {
            field.stringValue = label
            field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        }
        enter(format.label + "XX")
        try require(!advance.isEnabled, "Refuse a label longer than the filesystem limit")
        enter(format.label)
        try require(advance.isEnabled, "Allow the full volume label")
        advance.performClick(nil)
        try await wait("Review the separate image") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let create = find("Create", in: review),
              create.isEnabled else { throw Failure.missingButton }
        let reviewTexts = UIVerification.viewTree(from: review).compactMap { ($0 as? NSTextField)?.stringValue }
        try require(reviewTexts.contains(output.lastPathComponent), "Review names the distinct output")
        if format == .apfs {
            try require(reviewTexts.contains(where: { $0.contains("share APFS identifiers") }), "Explain that the two APFS images share identifiers")
        }
        if container == .fixedVHDX {
            try require(reviewTexts.contains(where: { $0.contains("VHDX source stays in place") && $0.contains("raw image") }),
                "Explain the difference between the source and the separate raw image")
        }
        if readOnlyDMG {
            try require(reviewTexts.contains(where: { $0.contains("DMG source stays in place") && $0.contains("raw image") }),
                "The review did not identify the DMG and its separate raw copy")
        }
        if container == .fixedVHD {
            try require(reviewTexts.contains(where: { $0.contains("fixed VHD footer and disk identifier stay the same") }),
                "The review identifies the preserved fixed VHD footer")
        }
        create.performClick(nil)
        try await wait("Publish the renamed image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let result = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let checked = try await RawDiskImageLayout.inspectVolumeLabels(result, excluding: [],
            apfsVerificationDirectory: partitionedAPFS ? browser.developmentStateDirectory : nil)
        guard checked.partitions.count == (partitionedAPFS ? 2 : 1), let partition = checked.partitions.last else { throw Failure.invalid }
        try require(checked.currentName(for: partition) == format.label && checked.formatName(for: partition) == format.rawValue,
            "Read back the label and filesystem from the separate copy")
        if partitionedAPFS {
            try require(partition.guidEntry?.name == previousLabel && partition.bytes.lowerBound > 1 << 20
                && checked.partitions.first.map { checked.format(for: $0) == .exFAT && checked.currentName(for: $0) == "Neighbor" } == true,
                "The GUID entry or the first filesystem changed")
        }
        if format == .hfsX { try await verifyCheckedHFSCatalog(result, label: format.label, settings: browser.settings) }
        let preserved = try await Task.detached {
            let before = try Data(contentsOf: original, options: .mappedIfSafe)
            let source = input == original ? before : try Data(contentsOf: input, options: .mappedIfSafe)
            guard SHA256.hash(data: source) == sourceHash else { return false }
            if format == .ext4, !readOnlyDMG { return true }
            let published = try Data(contentsOf: output, options: .mappedIfSafe)
            if container == .fixedVHD {
                guard published.count == source.count, published.suffix(512) == source.suffix(512) else { return false }
            }
            let copy = container == .fixedVHD ? Data(published.dropLast(512)) : published
            if format == .ext4 {
                guard before.count == copy.count else { return false }
                let start = Int(partition.bytes.lowerBound)
                var end = 0
                for offset in [start + 1_024, start + (128 << 20)] {
                    guard before[end..<(offset + 0x78)] == copy[end..<(offset + 0x78)],
                          copy[(offset + 0x78)..<(offset + 0x88)].elementsEqual(format.label.utf8),
                          before[(offset + 0x88)..<(offset + 0x3fc)] == copy[(offset + 0x88)..<(offset + 0x3fc)]
                    else { return false }
                    end = offset + 1_024
                }
                return before[end...] == copy[end...]
            }
            if format == .apfs {
                guard before.count == copy.count else { return false }
                var changed: Int?
                for start in stride(from: 0, to: before.count, by: 4_096) {
                    let block = start..<(start + 4_096)
                    guard before[block] != copy[block] else { continue }
                    guard changed == nil, before[(start + 32)..<(start + 36)].elementsEqual("APSB".utf8) else { return false }
                    changed = start
                }
                return changed.map { partition.bytes.contains(UInt64($0)) } == true
            }
            if format == .ntfs {
                let start = Int(partition.bytes.lowerBound)
                guard start == (partitionedNTFS ? 1 << 20 : 0) else { return false }
                let primary = start + 4 * 4_096 + 3 * 1_024, mirror = start + 8 * 4_096 + 3 * 1_024
                return before.count == copy.count && before[..<primary] == copy[..<primary]
                    && before[(primary + 1_024)..<mirror] == copy[(primary + 1_024)..<mirror]
                    && before[(mirror + 1_024)...] == copy[(mirror + 1_024)...]
            }
            let field = Int(partition.bytes.lowerBound) + 1_024 + 288
            let startBlock = before.withUnsafeBytes {
                Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: field, as: UInt32.self)))
            }
            let leaf = Int(partition.bytes.lowerBound) + (startBlock + 1) * 4_096
            return before.count == copy.count && before[..<leaf] == copy[..<leaf]
                && before[(leaf + 4_096)...] == copy[(leaf + 4_096)...]
        }.value
        try require(preserved, "Keep the original intact and preserve bytes outside the checked label records")
        let undone = await RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")).undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo retires only the renamed image")
    }

    private static func verifyCheckedHFSCatalog(_ row: FileEntry, label: String, settings: BrowserSettings) async throws {
        let properties = FilePropertiesWindowController(settings: settings, copyPaths: { _ in })
        guard let window = properties.window else { throw Failure.invalid }
        defer { window.close() }
        properties.show(urls: [row.url], diskImage: .init(entry: row, excludedCloudRoots: []))
        window.setFrameOrigin(.init(x: -12000, y: -12000))
        func checkLayout() -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: window).first { $0.name == "Check Layout" }
        }
        try await wait("Show the HFS image layout control") { !properties.model.isLoading && checkLayout() != nil }
        try require(checkLayout()?.accessibilityPerformPress() == true, "Check the HFS layout")
        try await wait("Show the checked HFS catalog") {
            let text = UIVerification.ownedAccessibilityTexts(in: window).joined(separator: " ")
            return text.contains("Checked catalog · 1 file") && text.contains(label)
        }
    }

    static func verifyStandaloneHeaderRebuild(in browser: BrowserViewController, root: URL, ext4: Bool,
                                                       wrapped: Bool = false) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let format = ext4 ? "ext4" : "HFSX"
        let label = ext4 ? "Reviewed ext4" : "Reviewed HFS Data"
        let guest = directory.appendingPathComponent(ext4 ? "ext4 Header Fixture.img" : "HFS Header Fixture.img")
        let output = directory.appendingPathComponent("Rebuilt \(format) Image.img")
        let member = directory.appendingPathComponent("Generated.txt")
        let fs = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            guard let item = try await fs.boundedEntries(in: directory, within: directory).entries.first(where: { $0.url == url })
            else { throw Failure.invalid }
            return item
        }
        let selectedFile = try await listed(member)
        guard let size = BlankDiskImageOptions.Size(rawValue: wrapped ? 144 : ext4 ? 132 : 64) else { throw Failure.invalid }
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent(ext4 ? "ext4-recovery-fixture" : "hfs-recovery-fixture"))
        let files = try await fixture.observeSelection([directory, member], preventingMaterialization: true)
        let layout: BlankDiskImageOptions.Layout = wrapped ? .guidExt4 : ext4 ? .volumeExt4 : .volumeHFSX
        let authored = try await fixture.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: label),
            named: guest.lastPathComponent, in: directory, observing: files, including: [selectedFile], chosenCloudRoots: [])
        let created = await fixture.performReceivedFile(authored)
        try require(created.result.disposition == .succeeded, "Create the populated \(format) fixture")
        let erasure: UInt64
        if wrapped {
            let initial = try await RawDiskImageLayout.inspect(listed(guest), excluding: [])
            guard let partition = initial.partitions.first(where: { $0.ext4Superblock != nil }) else { throw Failure.invalid }
            erasure = partition.bytes.lowerBound + UInt64(128 << 20)
        } else { erasure = 1_024 }
        let valid = try await Task.detached {
            let valid = try SHA256.hash(data: Data(contentsOf: guest, options: .mappedIfSafe))
            let file = try FileHandle(forUpdating: guest)
            try file.seek(toOffset: erasure)
            try file.write(contentsOf: Data(count: ext4 ? 1_024 : 512))
            try file.close()
            return valid
        }.value
        let original: URL
        if wrapped {
            let damaged = try await listed(guest)
            let converter = try await VHDXDiskImage.inspectFixedCopy(damaged, excluding: [])
            let copy = try await converter.prepareCopy(of: damaged, named: "Selected ext4.vhdx",
                observing: fixture.observeSelection([directory, guest], preventingMaterialization: true), excluding: [], using: fixture)
            try require(await fixture.performReceivedFile(copy).result.disposition == .succeeded, "Wrap the damaged ext4 guest")
            original = copy.destination
        } else { original = guest }
        let damaged = try await Task.detached { try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the image with the erased header") { !browser.isLoading && browser.rowsByURL[original] != nil }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [original])
        let action = ext4 ? #selector(BrowserViewController.rebuildExt4SuperblockInNewImage(_:))
            : #selector(BrowserViewController.rebuildHFSHeaderInNewImage(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              let window = browser.viewIfLoaded?.window else { throw Failure.missingButton }
        func openReview() async throws {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open detached \(format) recovery")
            try await wait("Review the volume, erased header and output name") { find("Create", in: window.attachedSheet?.contentView) != nil }
        }
        try await openReview()
        guard let sheet = window.attachedSheet?.contentView, let cancel = find("Cancel", in: sheet) else { throw Failure.missingButton }
        let review = UIVerification.viewTree(from: sheet).compactMap { ($0 as? NSTextField)?.stringValue }
        let expectedReview = wrapped ? "backup superblock" : ext4 ? "primary superblock" : "primary header"
        let scope = ext4 ? "changes only that superblock" : "catalog and allocation"
        try require(review.contains(output.lastPathComponent) && review.contains(where: {
            $0.contains(expectedReview) && $0.contains(label) && $0.contains(scope)
                && (!wrapped || $0.contains("raw image") && $0.contains("VHDX"))
        }),
            "The review lost the checked volume or the header being replaced")
        cancel.performClick(nil)
        try await wait("Cancel without creating a copy") { browser.operationPreparationTask == nil && window.attachedSheet == nil }
        try require(browser.lastRecoveryRecordID == nil && !FileManager.default.fileExists(atPath: output.path), "Cancel created an output")
        try await openReview()
        guard let create = find("Create", in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        create.performClick(nil)
        try await wait("Publish the separate recovered \(format) image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let resultLayout = try await RawDiskImageLayout.inspect(row, excluding: [])
        let header = resultLayout.partitions.first?.hfsVolumeHeader
        let checkedLabel: Bool
        if ext4 {
            checkedLabel = resultLayout.partitions.first?.ext4Superblock?.volumeLabel == label
        } else {
            checkedLabel = header?.format == .hfsX && header?.checkedCatalog?.volumeLabel == label && header?.checkedCatalog?.fileCount == 1
        }
        let same = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == valid
                && SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) == damaged
        }.value
        try require(resultLayout.scheme == (wrapped ? .guid : .volumeOnly) && checkedLabel && same,
            "The repaired image did not match the full authored image or changed the damaged original")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undo = await cold.undo(recordID: record)
        try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && FileManager.default.fileExists(atPath: original.path), "Cold Undo did not remove only the repaired image")
    }

    static func verifyAPFSHeaderRebuild(in browser: BrowserViewController, root: URL) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let original = directory.appendingPathComponent("Original.apfs")
        let output = directory.appendingPathComponent("Rebuilt APFS Image.img")
        let reservation = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("reservation.json"))) as? [String: String]
        guard let expected = reservation?["apfsRecoveredSHA256"], expected.utf8.count == 64,
              let engine = browser.recoverableFileOperations else { throw Failure.invalid }
        let before = try Data(contentsOf: original), block = 4_096
        try require(before.count == 1 << 20 && before.prefix(block).allSatisfy({ $0 == 0 }), "The generated APFS locator was present")
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [original])
        let action = #selector(BrowserViewController.rebuildAPFSHeaderInNewImage(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open the detached APFS recovery review")
        try await wait("Review the checked APFS checkpoint and copy name") {
            browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
        }
        guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let button = find("Create", in: view) else { throw Failure.missingButton }
        let text = UIVerification.viewTree(from: view).compactMap { ($0 as? NSTextField)?.stringValue }
        try require(text.contains(output.lastPathComponent) && text.contains(where: { $0.contains("checkpoint 10") })
            && button.isEnabled, "The review did not identify the exact checkpoint")
        button.performClick(nil)
        try await wait("Publish the recovered APFS copy") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }), let record = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let layout = try await RawDiskImageLayout.inspect(row, excluding: [])
        let after = try Data(contentsOf: output)
        let unchanged = try Data(contentsOf: original)
        let format = layout.partitions.first?.apfsHeader
        try require(layout.scheme == .volumeOnly && format?.checkpoint?.transaction == 10 && format?.volumes?.count == 1,
            "The restored file did not read as the checked standalone APFS data container")
        let hash = SHA256.hash(data: after).map { String(format: "%02x", $0) }.joined()
        try require(hash == expected && after.dropFirst(block) == before.dropFirst(block) && unchanged == before,
            "The separate repaired copy did not match its independent generated data")
        let undo = await engine.undo(recordID: record)
        try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo did not settle the separate repaired APFS copy")
    }

    static func verifyAppleFormattedAPFSHeaderRebuild(in browser: BrowserViewController, root: URL) async throws {
        let folder = root.appendingPathComponent("source", isDirectory: true)
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("apfs-repair-fixture"))
        guard let size = BlankDiskImageOptions.Size(rawValue: 66) else { throw Failure.invalid }
        let options = BlankDiskImageOptions(layout: .guidAPFSCaseSensitive, size: size,
            volumeLabel: "Generated APFS", logicalSectorSize: .fourKiB)
        let authored = try await RawDiskImageLayout.prepareNewAPFSVolume(options, named: "Erased Guest.img", in: folder,
            observing: fixture.observeSelection([folder], preventingMaterialization: true), excluding: [], using: fixture)
        try require(await fixture.performReceivedFile(authored).result.disposition == .succeeded, "Author an unmounted Apple APFS file")
        let seed = authored.destination, fs = LocalFileSystem()
        func row(_ url: URL) async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: folder, within: folder).entries
            guard let match = rows.first(where: { $0.url == url }) else { throw Failure.invalid }
            return match
        }
        let originalLayout = try await RawDiskImageLayout.inspect(row(seed), excluding: [])
        guard let partition = originalLayout.partitions.first, let id = partition.apfsHeader?.uuid else { throw Failure.invalid }
        try await Task.detached {
            let editor = try FileHandle(forUpdating: seed)
            defer { try? editor.close() }
            try editor.seek(toOffset: partition.bytes.lowerBound)
            try editor.write(contentsOf: Data(count: 4_096))
            try editor.synchronize()
        }.value
        let raw = try await row(seed)
        let converter = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
        let wrapped = try await converter.prepareCopy(of: raw, named: "Selected.vhdx",
            observing: fixture.observeSelection([folder, seed], preventingMaterialization: true), excluding: [], using: fixture)
        try require(await fixture.performReceivedFile(wrapped).result.disposition == .succeeded, "Wrap the exact erased guest as fixed VHDX")
        let original = wrapped.destination, output = folder.appendingPathComponent("Rebuilt APFS Image.img")
        let sourceHash = try await Task.detached { try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) }.value
        browser.loadLocation()
        try await wait("List the VHDX with one erased locator") { !browser.isLoading && browser.rowsByURL[original] != nil }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [original])
        let action = #selector(BrowserViewController.rebuildAPFSHeaderInNewImage(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open the native APFS copy review")
        try await wait("Show the independently checked APFS repair sheet") {
            find("Create", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
        }
        guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let create = find("Create", in: review) else { throw Failure.missingButton }
        let labels = UIVerification.viewTree(from: review).compactMap { ($0 as? NSTextField)?.stringValue }
        try require(labels.contains(output.lastPathComponent) && labels.contains(where: {
            $0.contains("filesystem checker") && $0.contains("VHDX") && $0.contains("raw image")
        }), "Review must describe the separate raw output and its Apple filesystem check")
        create.performClick(nil)
        try await wait("Publish the independently checked output") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        let repaired = try await RawDiskImageLayout.inspect(row(output), excluding: [])
        let unchanged = try await Task.detached {
            let input = try Data(contentsOf: seed, options: .mappedIfSafe)
            let out = try Data(contentsOf: output, options: .mappedIfSafe)
            let hash = try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe))
            let start = Int(partition.bytes.lowerBound), end = start + 4_096
            return input.prefix(start) == out.prefix(start) && input.dropFirst(end) == out.dropFirst(end)
                && hash == sourceHash
        }.value
        try require(repaired.partitions.first?.apfsHeader?.uuid == id && unchanged, "Preserve the wrapper, identifiers and every other guest byte")
        guard let record = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let undone = await RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history")).undo(recordID: record)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo removes the separate APFS recovery output")
    }

    enum FATRepairFixture: Sendable { case allocation, boot, information }

    static func verifyFATRebuild(in browser: BrowserViewController, root: URL, mode: FATRepairFixture, fourKiB: Bool) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let original = directory.appendingPathComponent("Original.img")
        let name = switch mode {
        case .allocation: "Rebuilt FAT Image.img"
        case .boot: "Rebuilt FAT32 Image.img"
        case .information: "Rebuilt FAT32 Free Space.img"
        }
        let output = directory.appendingPathComponent(name)
        let journal = root.appendingPathComponent("fat-image-repair-history")
        let engine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation)
        defer { browser.recoverableFileOperations = engine }
        let member = directory.appendingPathComponent("CHECK.TXT")
        try Data((0..<3_151).map(UInt8.init(truncatingIfNeeded:))).write(to: member, options: .withoutOverwriting)
        let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let sector: UInt64 = fourKiB ? 4_096 : 512
        guard let input = rows.first(where: { $0.url == member }), let size = BlankDiskImageOptions.Size(rawValue: fourKiB ? 259 : 64),
              browser.recoverableFileOperations != nil else { throw Failure.invalid }
        let fixture = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("fat-table-fixture"))
        let selected = try await fixture.observeSelection([directory, member], preventingMaterialization: true)
        let seed = try await fixture.prepareBlankDiskImage(.init(layout: .guidFAT32, size: size, volumeLabel: "IMAGECHECK",
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512),
            named: original.lastPathComponent, in: directory, observing: selected, including: [input], chosenCloudRoots: [])
        let created = await fixture.performReceivedFile(seed)
        try require(created.result.disposition == .succeeded, "Create the populated generated FAT image")
        let initial = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        guard let pristineRow = initial.first(where: { $0.url == original }) else { throw Failure.invalid }
        let pristine = try await RawDiskImageLayout.inspect(pristineRow, excluding: [])
        guard let partition = pristine.partitions.first else { throw Failure.invalid }
        let digests = try await Task.detached {
            let before = try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe))
            let handle = try FileHandle(forUpdating: original)
            defer { try? handle.close() }
            try handle.seek(toOffset: partition.bytes.lowerBound)
            guard let boot = try handle.read(upToCount: 512), boot.count == 512 else { throw Failure.invalid }
            let (reserved, sectors) = boot.withUnsafeBytes { buffer in
                (UInt64(UInt16(littleEndian: buffer.loadUnaligned(fromByteOffset: 14, as: UInt16.self))),
                 UInt64(UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: 36, as: UInt32.self))))
            }
            guard (1...1_536).contains(sectors), reserved > 0 else { throw Failure.invalid }
            let start = partition.bytes.lowerBound
            let erasures: [(UInt64, Int)] = switch mode {
            case .allocation: [(start + (reserved + sectors) * sector, Int(sectors * sector))]
            case .boot: [(start, Int(sector))]
            case .information: [(start + sector, Int(sector)), (start + 7 * sector, Int(sector))]
            }
            for (offset, length) in erasures {
                try handle.seek(toOffset: offset)
                try handle.write(contentsOf: Data(count: length))
            }
            try handle.synchronize()
            return (pristine: before, damaged: try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)))
        }.value
        browser.loadLocation()
        try await wait("List the FAT image with erased metadata") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[original] != nil
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == original }) else { throw Failure.invalid }
        let damaged = try await RawDiskImageLayout.inspect(row, excluding: [])
        let damagedBoot = damaged.partitions.first?.fat32BootRecord
        let correctDamage = switch mode {
        case .allocation: damagedBoot?.allocationCheck == .failure(.disagreeingCopies)
        case .boot: damagedBoot == nil
        case .information: damagedBoot?.allocation?.checkedMirror == true
        }
        try require(correctDamage, "The checked fixture did not expose the targeted FAT metadata")
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [original])
        let action = switch mode {
        case .allocation: #selector(BrowserViewController.rebuildFATMirrorInNewImage(_:))
        case .boot: #selector(BrowserViewController.rebuildFAT32BootInNewImage(_:))
        case .information: #selector(BrowserViewController.rebuildFAT32InformationInNewImage(_:))
        }
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        func showReview() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Open the detached FAT recovery review")
            try await wait("Review the exact table and image name") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create", in: $0) != nil } == true
            }
            guard let review = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return review
        }
        let first = try await showReview()
        if mode != .allocation {
            let detail = mode == .boot ? "main boot sector" : "both erased FSInfo sectors"
            try require(UIVerification.viewTree(from: first).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains(detail) }, "The FAT32 review did not show the erased metadata")
        }
        guard let cancel = find("Cancel", in: first) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel FAT recovery") {
            browser.operationPreparationTask == nil && browser.viewIfLoaded?.window?.attachedSheet == nil
        }
        try require(!FileManager.default.fileExists(atPath: output.path), "Cancelling created an image")
        let view = try await showReview()
        guard let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "Full name, including extension" }),
              let button = find("Create", in: view) else { throw Failure.missingButton }
        try require(field.stringValue == output.lastPathComponent && button.isEnabled, "Name the reviewed separate FAT image")
        button.performClick(nil)
        try await wait("Publish the recovered FAT copy") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let repaired = browser.displayedEntries.first(where: { $0.url == output }), let id = browser.lastRecoveryRecordID
        else { throw Failure.invalid }
        let checked = try await RawDiskImageLayout.inspect(repaired, excluding: [])
        let matches = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == digests.pristine
                && SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) == digests.damaged
        }.value
        try require(checked == pristine && matches, "Recovery changed bytes outside the erased FAT metadata")
        let cold = RecoverableFileOperations(journalDirectory: journal)
        let undo = await cold.undo(recordID: id)
        try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "The exact repaired copy did not move into Undo custody")
    }

    enum GUIDRepairFixture: Sendable { case primaryTable, backupTable, backupChecksum, relocation, protectiveMBR }

    static func verifyGUIDTableRebuild(in browser: BrowserViewController, root: URL, mode: GUIDRepairFixture) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let fixtureEngine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("guid-fixture-history"))
        let observation = try await fixtureEngine.observeSelection([directory], preventingMaterialization: true)
        guard let capacity = BlankDiskImageOptions.Size(rawValue: BlankDiskImageOptions.Layout.guidFAT16.minimumSizeMiB),
              browser.recoverableFileOperations != nil else { throw Failure.invalid }
        let options = BlankDiskImageOptions(layout: .guidFAT16, size: capacity, volumeLabel: "Recovery")
        let plan = try await fixtureEngine.prepareBlankDiskImage(options, named: "Missing GUID Table.img", in: directory,
            observing: observation, chosenCloudRoots: [])
        let created = await fixtureEngine.performReceivedFile(plan)
        try require(created.result.disposition == .succeeded, "Create the detached GUID rebuild fixture")
        let source = plan.destination, output = directory.appendingPathComponent("Recovered.img")
        let digests = try await Task.detached {
            let original = try Data(contentsOf: source, options: .mappedIfSafe)
            let preserved = mode == .relocation ? 1_024..<(original.count - 16_896) : 0..<original.count
            let healthy = SHA256.hash(data: original[preserved])
            let file = try FileHandle(forUpdating: source)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            switch mode {
            case .relocation:
                try file.truncate(atOffset: size + (8 << 20))
            case .backupChecksum:
                let slot = size - 512 + 16
                try file.seek(toOffset: slot)
                guard let byte = try file.read(upToCount: 1)?.first else { throw Failure.invalid }
                try file.seek(toOffset: slot)
                try file.write(contentsOf: Data([byte ^ 0x01]))
            case .protectiveMBR:
                try file.seek(toOffset: 0)
                try file.write(contentsOf: Data(count: 512))
            case .primaryTable, .backupTable:
                try file.seek(toOffset: mode == .primaryTable ? 512 : size - 16_896)
                try file.write(contentsOf: Data(count: 16_896))
            }
            try file.synchronize()
            return (healthy, SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe)), preserved)
        }.value
        browser.loadLocation()
        try await wait("List the generated raw image") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[source] != nil
        }
        browser.focusBrowserContent()
        browser.renderFilePresentation(selection: [source])
        let selector = #selector(BrowserViewController.rebuildGUIDTableInNewImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(selector, in: menu) else { throw Failure.missingButton }
        func show() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(selector, to: browser, from: item),
                "Dispatch the regular-file GUID rebuild action")
            try await wait("Review rebuilding the GUID table") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        let first = try await show()
        let phrase = switch mode {
        case .relocation: "Move the checked backup GUID table"
        case .protectiveMBR: "erased protective MBR"
        case .backupChecksum: "backup GUID header checksum"
        case .primaryTable: "recovered primary GUID table"
        case .backupTable: "recovered backup GUID table"
        }
        try require(UIVerification.viewTree(from: first).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.contains(phrase) },
            "The review names the checked GUID repair")
        guard let cancel = find("Cancel", in: first) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Dismiss the rebuild without writing") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(browser.lastRecoveryRecordID == nil && !FileManager.default.fileExists(atPath: output.path),
            "Cancel published an image or a recovery record")
        browser.focusBrowserContent()
        let second = try await show()
        guard let field = UIVerification.viewTree(from: second).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "Full name, including extension" }),
              let create = find("Create", in: second) else { throw Failure.missingButton }
        field.stringValue = "Recovered.vhd"
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        try require(!create.isEnabled, "The raw GUID rebuild accepted another wrapper")
        field.stringValue = output.lastPathComponent
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        try require(create.isEnabled, "The rebuild sheet refused a valid raw-image name")
        create.performClick(nil)
        try await wait("Publish the rebuilt image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.displayedEntries.contains { $0.url == output }
        }
        guard let row = browser.displayedEntries.first(where: { $0.url == output }),
              let recordID = browser.lastRecoveryRecordID else { throw Failure.invalid }
        let layout = try await RawDiskImageLayout.inspect(row, excluding: [])
        let verified = try await Task.detached {
            let image = try Data(contentsOf: output, options: .mappedIfSafe)
            let before = try Data(contentsOf: source, options: .mappedIfSafe)
            return before.count == image.count && SHA256.hash(data: before) == digests.1
                && SHA256.hash(data: image[digests.2]) == digests.0
        }.value
        try require(verified && layout.scheme == .guid && layout.partitions.count == 1
            && layout.partitions.first?.fat16BootRecord?.volumeLabel == "RECOVERY",
            "The rebuilt file did not exactly match the healthy reference or the source changed")
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let undo = await cold.undo(recordID: recordID)
        try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not move the rebuilt copy into history")
        let originalPreserved = try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digests.1
        }.value
        try require(originalPreserved, "Cold Undo changed the unrepaired source")
    }

    static func verifyBlankAPFSImages(in browser: BrowserViewController, root: URL, allocationOnly: Bool, paired: Bool,
                                              dualAPFS: Bool = false, fat32Pair: Bool = false) async throws {
        let action = paired ? #selector(BrowserViewController.createDiskImageWithSelectedFiles(_:))
            : #selector(BrowserViewController.createBlankDiskImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let label = "Traverse Café"
        let exchangeFormat = fat32Pair ? "FAT32" : "exFAT"
        let exchangeLabel = fat32Pair ? "EXCHANGE" : "Exchange 書"
        let otherAPFSLabel = "Second Project 別"
        let secondCheck = root.appendingPathComponent("generated-apfs-check", isDirectory: true)
        if dualAPFS { try FileManager.default.createDirectory(at: secondCheck, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]) }
        let input: [String: Data] = paired ? ["NOTES.TXT": Data("Generated exchange file.\n".utf8),
                                               (fat32Pair ? "BYTES.BIN" : "Bytes.bin"): Data([0, 0x18, 0xff, 0x20])] : [:]
        if paired {
            try await Task.detached {
                for (name, data) in input {
                    try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
                }
            }.value
            browser.loadLocation()
            try await wait("List the generated exchange inputs") {
                !browser.isLoading && browser.orderingTask == nil
                    && input.keys.allSatisfy { browser.rowsByURL[directory.appendingPathComponent($0)] != nil }
            }
        }
        var identities = Set<UUID>()
        var images = [URL]()
        let pairedTitle = "APFS + \(exchangeFormat) (GUID)"
        let examples: [(String, String, Bool, Bool, Int)] = if paired { [(pairedTitle, "Exchange.img", false, true, 512),
            (pairedTitle, "Exchange 4 KiB.img", false, true, 4_096),
            (pairedTitle, "Exchange Read Only.dmg", false, true, 512)] }
            else if dualAPFS { [("APFS + APFS (GUID)", "Two APFS.img", false, true, 512),
                ("APFS + APFS (GUID)", "Two APFS 4 KiB.img", false, true, 4_096),
                ("APFS + APFS (GUID)", "Two APFS Read Only.dmg", false, true, 512)] }
            else if allocationOnly { [("APFS (GUID)", "Mac with Limits.img", false, true, 512)] }
            else { [("APFS (volume only)", "Mac.img", false, false, 512),
            ("APFS Case-sensitive (volume only)", "Mac Sensitive.img", true, false, 512),
            ("APFS (GUID)", "Mac GUID.img", false, true, 512), ("APFS Case-sensitive (GUID)", "Mac GUID Sensitive.img", true, true, 512),
            ("APFS (GUID)", "Mac GUID 4 KiB.img", false, true, 4_096),
            ("APFS (volume only)", "Mac Read Only.dmg", false, false, 512),
            ("APFS Case-sensitive (GUID)", "Mac GUID Read Only.dmg", true, true, 512)] }
        for (title, name, sensitive, isGUID, sectors) in examples {
            if paired { browser.renderFilePresentation(selection: Set(input.keys.map { directory.appendingPathComponent($0) })) }
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open New Disk Image")
            try await wait("Show APFS image options") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
            guard let content = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingSheet }
            let controls = UIVerification.viewTree(from: content)
            guard let layout = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Disk image layout" }),
                  let capacity = controls.compactMap({ $0 as? NSComboBox }).first(where: { $0.accessibilityLabel() == "Disk image capacity in MiB" }),
                  let filename = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Image filename" }),
                  let volume = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Volume name" }),
                  let select = layout.action, let create = find("Create Image", in: content) else { throw Failure.missingButton }
            layout.selectItem(withTitle: title)
            _ = NSApp.sendAction(select, to: layout.target, from: layout)
            let largeFAT32 = fat32Pair && sectors == 4_096
            let capacityMiB = largeFAT32 ? 350 : paired || dualAPFS ? 152 : allocationOnly ? 96 : isGUID ? 66 : 64
            if paired || dualAPFS { try require(capacity.stringValue == "130", "The paired layout did not offer its minimum capacity") }
            capacity.stringValue = String(largeFAT32 ? 152 : capacityMiB)
            filename.stringValue = "Wrong.vhd"
            volume.stringValue = label
            volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
            try require(!create.isEnabled, "APFS offered an unsupported fixed VHD envelope")
            filename.stringValue = name
            volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
            if sectors == 4_096 {
                guard let sector = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Logical sector size" }),
                      sector.isEnabled, let action = sector.action else { throw Failure.missingButton }
                sector.selectItem(withTitle: "4 KiB")
                _ = NSApp.sendAction(action, to: sector.target, from: sector)
                if largeFAT32 {
                    try require(capacity.stringValue == "323", "The 4 KiB paired image did not show the larger FAT32 minimum")
                    capacity.stringValue = String(capacityMiB)
                }
                filename.stringValue = "Wrong 4 KiB.dmg"
                volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
                try require(!create.isEnabled, "A 4 KiB GUID image offered an incompatible DMG envelope")
                filename.stringValue = name
                volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
            }
            if paired {
                let fields = controls.compactMap { $0 as? NSTextField }
                let currentControls = UIVerification.viewTree(from: content)
                guard volume.accessibilityLabel() == "APFS volume name",
                      let second = fields.first(where: { $0.accessibilityLabel() == "\(exchangeFormat) volume name" }),
                      let split = fields.first(where: { $0.accessibilityLabel() == "APFS size in MiB" }),
                      let gap = fields.first(where: { $0.accessibilityLabel() == "Unallocated space in MiB" }),
                      let review = fields.first(where: { $0.accessibilityIdentifier() == "disk-image-volume-capacities" }),
                      !second.isHiddenOrHasHiddenAncestor && !split.isHiddenOrHasHiddenAncestor,
                      currentControls.compactMap({ $0 as? NSTextField }).contains(where: {
                          $0.accessibilityIdentifier() == "disk-image-fixed-file-volume" && !$0.isHiddenOrHasHiddenAncestor
                              && $0.stringValue == "Selected files go on \(exchangeFormat)"
                      }), !currentControls.compactMap({ $0 as? NSPopUpButton }).contains(where: {
                          $0.accessibilityLabel() == "Volume for selected files" && !$0.isHiddenOrHasHiddenAncestor
                      }) else { throw Failure.missingButton }
                gap.stringValue = "4"
                split.stringValue = "105"
                split.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: split))
                try require(!create.isEnabled && review.stringValue.isEmpty, "The split left too little space for the exchange volume")
                split.stringValue = "74"
                second.stringValue = "Bad/Name"
                second.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: second))
                try require(!create.isEnabled, "An invalid exchange volume name reached Create Image")
                second.stringValue = fat32Pair ? exchangeLabel.lowercased() : exchangeLabel
                second.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: second))
                try require(create.isEnabled && review.stringValue.hasPrefix("APFS 74 MiB · \(exchangeFormat) ")
                    && review.stringValue.contains("4 MiB unallocated"), "The dialog did not review both capacities and the gap")
            }
            if dualAPFS {
                let fields = UIVerification.viewTree(from: content).compactMap { $0 as? NSTextField }
                guard volume.accessibilityLabel() == "First APFS volume name",
                      let second = fields.first(where: { $0.accessibilityLabel() == "Second APFS volume name" }),
                      let split = fields.first(where: { $0.accessibilityLabel() == "First APFS size in MiB" }),
                      let gap = fields.first(where: { $0.accessibilityLabel() == "Unallocated space in MiB" }),
                      let review = fields.first(where: { $0.accessibilityIdentifier() == "disk-image-volume-capacities" }),
                      !second.isHiddenOrHasHiddenAncestor, !split.isHiddenOrHasHiddenAncestor else { throw Failure.missingButton }
                gap.stringValue = "4"
                split.stringValue = "85"
                split.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: split))
                try require(!create.isEnabled, "The split left too little for the second APFS container")
                split.stringValue = "74"
                second.stringValue = "Invalid/Name"
                second.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: second))
                try require(!create.isEnabled, "The second APFS volume accepted an invalid name")
                second.stringValue = otherAPFSLabel
                second.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: second))
                try require(create.isEnabled && review.stringValue.hasPrefix("First APFS 74 MiB · Second APFS ")
                    && review.stringValue.contains("4 MiB unallocated"), "The review omitted an independent APFS capacity")
            }
            if allocationOnly || paired || dualAPFS {
                let fields = UIVerification.viewTree(from: content).compactMap { $0 as? NSTextField }
                let prefix = dualAPFS ? "First APFS" : "APFS"
                guard let reserve = fields.first(where: { $0.accessibilityLabel() == "\(prefix) reserve in MiB" }),
                      let quota = fields.first(where: { $0.accessibilityLabel() == "\(prefix) quota in MiB" }),
                      !reserve.isHiddenOrHasHiddenAncestor && !quota.isHiddenOrHasHiddenAncestor else { throw Failure.missingButton }
                reserve.stringValue = "50"
                quota.stringValue = "48"
                quota.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: quota))
                try require(!create.isEnabled, "APFS accepted a reserve above its quota")
                reserve.stringValue = "16"
                quota.stringValue = "96"
                quota.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: quota))
                try require(!create.isEnabled, "APFS accepted a quota larger than the GUID partition")
                quota.stringValue = "48"
                quota.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: quota))
            }
            try require(create.isEnabled, "APFS refused a valid detached image name and volume label")
            create.performClick(nil)
            let output = directory.appendingPathComponent(name)
            try await wait("Create the detached APFS image") {
                browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                    && browser.rowsByURL[output] != nil
            }
            guard let index = browser.rowsByURL[output], browser.displayedEntries.indices.contains(index) else { throw Failure.invalid }
            let row = browser.displayedEntries[index]
            let observed = try await RawDiskImageLayout.inspect(row, excluding: [])
            guard let apfs = observed.partitions.first?.apfsHeader, let uuid = apfs.uuid, let volumes = apfs.volumes,
                  volumes.count == 1, let saved = volumes.first else { throw Failure.invalid }
            let dmg = name.hasSuffix(".dmg")
            try require(observed.imageFormat == (dmg ? .udif : .raw)
                && (row.byteCount.map { dmg ? $0 > Int64(observed.byteCount) : $0 == Int64(observed.byteCount) } == true),
                "The created image did not match its reviewed envelope and guest capacity")
            try require(observed.scheme == (isGUID ? .guid : .volumeOnly)
                && observed.byteCount == UInt64(capacityMiB) << 20 && apfs.blockBytes == 4096
                && saved.role == .unassigned && saved.caseSensitive == sensitive && saved.encryptionFlags == .unencrypted
                && saved.name == label && identities.insert(uuid).inserted && identities.insert(saved.uuid).inserted,
                "The new image did not retain its selected case mode, volume label and fresh identities")
            if allocationOnly || paired || dualAPFS {
                try require(saved.space?.reserveBytes == 16 << 20 && saved.space?.quotaBytes == 48 << 20,
                    "The new APFS volume did not have the exact reviewed reserve and quota")
            }
            try require(observed.canVerifyAPFSImage == !isGUID, "Read-only verification was offered for the wrong container")
            guard let partitionID = observed.partitions.first?.id else { throw Failure.invalid }
            try require(observed.canVerifyAPFSPartition(partitionID) == isGUID
                && !observed.canVerifyAPFSPartition(partitionID + 1_000), "APFS partition verification selected the wrong extent")
            if name == "Mac.img" || name == "Mac GUID.img" || name == "Mac GUID 4 KiB.img" || dmg && !dualAPFS {
                let scratch = isGUID || dmg ? root.appendingPathComponent("app-apfs-verification", isDirectory: true) : nil
                try await verifyAPFSImageProperties(row, settings: browser.settings, scratch: scratch)
            }
            if isGUID {
                guard let disk = observed.diskGUID, let partition = observed.partitions.first, let detail = partition.guidEntry
                else { throw Failure.invalid }
                try require(observed.logicalSectorBytes == sectors && partition.bytes.lowerBound == 1 << 20
                    && detail.name == label && identities.insert(disk).inserted && identities.insert(detail.identity).inserted,
                    "The new APFS image did not have the reviewed GUID layout and independent identities")
                if paired {
                    let secondStart: UInt64 = 75 << 20
                    let gapStart: UInt64 = UInt64(capacityMiB - 4) << 20
                    let tableBytes: UInt64 = 16_384 + UInt64(sectors)
                    let secondEnd = gapStart - tableBytes
                    try require(observed.partitions.count == 2 && partition.bytes.upperBound == secondStart,
                        "The first APFS partition did not match the reviewed size")
                    let exchange = observed.partitions[1]
                    guard let details = exchange.guidEntry else { throw Failure.invalid }
                    let expectedExtent = secondStart..<secondEnd
                    try require(exchange.kind == .basicData && exchange.bytes == expectedExtent,
                        "The second partition did not match the reviewed exchange extent")
                    try require(details.name == exchangeLabel && identities.insert(details.identity).inserted,
                        "The second partition did not have a separate GUID and label")
                    try require(saved.reportedFiles == 0, "The paired image added the selection to APFS")
                    if fat32Pair {
                        guard let record = exchange.fat32BootRecord, let allocation = record.allocation else { throw Failure.invalid }
                        try require(record.capacity == secondEnd - secondStart && record.volumeLabel == exchangeLabel
                            && allocation.checkedMirror && allocation.freeBytes > 0 && allocation.badClusters == 0,
                            "The FAT32 geometry or mirrored allocation did not match the reviewed image")
                        try await verifyGeneratedFAT32Payloads(input, in: output, partition: expectedExtent, sectorBytes: sectors)
                    } else {
                        guard let record = exchange.exFATBootRecord, let metadata = record.rootMetadata else { throw Failure.invalid }
                        try require(record.capacity == secondEnd - secondStart && metadata.volumeLabel == exchangeLabel,
                            "The exFAT boot metadata did not match the reviewed space and label")
                        try require(metadata.freeBytes > 0 && !record.markedDirty && !record.reportsMediaFailure,
                            "The exFAT volume did not have checked free space and clean metadata")
                        try await verifyGeneratedExFATPayloads(input, in: output, partition: expectedExtent, sectorBytes: sectors)
                    }
                }
                if dualAPFS {
                    let gapStart = UInt64(capacityMiB - 4) << 20
                    let sectorEnd = gapStart - (16_384 + UInt64(sectors))
                    let end = sectorEnd - sectorEnd % 4_096
                    let start: UInt64 = 75 << 20
                    guard observed.partitions.count == 2, partition.bytes.upperBound == start else { throw Failure.invalid }
                    let other = observed.partitions[1]
                    guard let header = other.apfsHeader, let container = header.uuid, let second = header.volumes?.first,
                          header.volumes?.count == 1, let entry = other.guidEntry else { throw Failure.invalid }
                    try require(other.id == 2 && other.bytes == start..<end && header.capacity == end - start
                        && other.kind == .apfs && entry.name == otherAPFSLabel && second.name == otherAPFSLabel
                        && identities.insert(entry.identity).inserted && identities.insert(container).inserted
                        && identities.insert(second.uuid).inserted && !second.caseSensitive && second.reportedFiles == 0
                        && second.space?.reserveBytes == 0 && second.space?.quotaBytes == 0,
                        "The second APFS container did not preserve its own extent, identity and default allocation")
                    for id in [partition.id, other.id] {
                        try require(try await observed.verifyAPFSImage(row, partitionID: id, scratchDirectory: secondCheck, excluding: []),
                            "The published APFS partition did not pass read-only verification")
                    }
                    try require(FileManager.default.contentsOfDirectory(atPath: secondCheck.path).isEmpty,
                        "APFS verification left named scratch files")
                }
            }
            images.append(output)
        }
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
        let history = try await cold.inspectExistingHistory().records.filter { $0.state == "committed" && $0.canUndo }
        try require(history.count == images.count, "Image creation omitted its independent Undo records")
        for record in history {
            let undone = await cold.undo(recordID: record.id)
            try require(undone.result.disposition == .succeeded, "Cold Undo could not retire a created APFS image")
        }
        try require(images.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "Cold Undo left a generated APFS image in the source folder")
        if dualAPFS {
            let historyNames = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("unused-history").path)
            try require(!historyNames.contains { $0.hasPrefix(".apfs-scratch-") }, "The formatter left a named scratch file")
        }
        let preserved = await Task.detached {
            input.allSatisfy { name, data in
                OperationAccessFixtureIO.readRegular(directory.appendingPathComponent(name), maximum: data.count) == data
            }
        }.value
        try require(preserved, "Creating or undoing the image changed a selected file")
    }

    private static func verifyGeneratedFAT32Payloads(_ expected: [String: Data], in image: URL,
                                                     partition: Range<UInt64>, sectorBytes: Int) async throws {
        try await Task.detached {
            let file = try FileHandle(forReadingFrom: image)
            defer { try? file.close() }
            func read(_ offset: UInt64, _ count: Int) throws -> Data {
                let capacity = partition.upperBound - partition.lowerBound
                guard offset < capacity, UInt64(count) <= capacity - offset else { throw Failure.invalid }
                try file.seek(toOffset: partition.lowerBound + offset)
                guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw Failure.invalid }
                return bytes
            }
            func number<T: FixedWidthInteger>(_ bytes: Data, _ offset: Int, _ type: T.Type) -> UInt64 {
                UInt64(bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) })
            }
            let boot = try read(0, 512), sector = UInt64(sectorBytes)
            let firstFAT = number(boot, 14, UInt16.self) * sector
            let fatSize = number(boot, 36, UInt32.self) * sector
            let clusterBytes = Int(boot[13]) * sectorBytes
            let heap = firstFAT + 2 * fatSize
            guard boot[16] == 2, number(boot, 11, UInt16.self) == sector, clusterBytes >= sectorBytes,
                  number(boot, 28, UInt32.self) == partition.lowerBound / sector,
                  number(boot, 44, UInt32.self) == 2,
                  try read(number(boot, 50, UInt16.self) * sector, 512) == boot else { throw Failure.invalid }
            let root = try read(heap, clusterBytes)
            for (name, expectedBytes) in expected {
                let parts = name.split(separator: ".").map(String.init)
                guard parts.count == 2 else { throw Failure.invalid }
                let alias = parts[0].padding(toLength: 8, withPad: " ", startingAt: 0)
                    + parts[1].padding(toLength: 3, withPad: " ", startingAt: 0)
                guard let offset = stride(from: 0, to: root.count, by: 32).first(where: {
                    root[$0..<$0 + 11].elementsEqual(alias.utf8) && root[$0 + 11] & 0x18 == 0
                }), number(root, offset + 28, UInt32.self) == UInt64(expectedBytes.count) else { throw Failure.invalid }
                let cluster = number(root, offset + 20, UInt16.self) << 16 | number(root, offset + 26, UInt16.self)
                guard cluster >= 3, cluster * 4 < fatSize, expectedBytes.count <= clusterBytes else { throw Failure.invalid }
                let entry = try read(firstFAT + cluster * 4, 4)
                guard number(entry, 0, UInt32.self) & 0x0fff_ffff >= 0x0fff_fff8,
                      try read(firstFAT + fatSize + cluster * 4, 4) == entry,
                      try read(heap + (cluster - 2) * UInt64(clusterBytes), expectedBytes.count) == expectedBytes else {
                    throw Failure.invalid
                }
            }
        }.value
    }

    private static func verifyGeneratedExFATPayloads(_ expected: [String: Data], in image: URL,
                                                     partition: Range<UInt64>, sectorBytes: Int) async throws {
        try await Task.detached {
            let file = try FileHandle(forReadingFrom: image)
            defer { try? file.close() }
            func read(_ offset: UInt64, _ count: Int) throws -> Data {
                guard partition.contains(offset), UInt64(count) <= partition.upperBound - offset else { throw Failure.invalid }
                try file.seek(toOffset: offset)
                guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw Failure.invalid }
                return bytes
            }
            func number<T: FixedWidthInteger>(_ bytes: Data, _ from: Int, _ type: T.Type) -> UInt64 {
                UInt64(bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: from, as: T.self)) })
            }
            let boot = try read(partition.lowerBound, 512)
            guard boot[108] == (sectorBytes == 512 ? 9 : 12), boot[109] == (sectorBytes == 512 ? 3 : 0) else { throw Failure.invalid }
            let heap = partition.lowerBound + number(boot, 88, UInt32.self) * UInt64(sectorBytes)
            let root = number(boot, 96, UInt32.self)
            guard root >= 2 else { throw Failure.invalid }
            let rows = try read(heap + (root - 2) * 4_096, 4_096)
            var actual: [String: Data] = [:]
            for offset in stride(from: 96, to: rows.count - 95, by: 96) {
                if rows[offset] == 0 { break }
                let units = Int(rows[offset + 35]), start = number(rows, offset + 52, UInt32.self)
                guard rows[offset] == 0x85, rows[offset + 1] == 2, rows[offset + 32] == 0xc0, rows[offset + 64] == 0xc1,
                      (1...15).contains(units), start >= 2 else { throw Failure.invalid }
                let name = String(decoding: (0..<units).map { UInt16(number(rows, offset + 66 + 2 * $0, UInt16.self)) }, as: UTF16.self)
                guard let bytes = expected[name], actual[name] == nil, bytes.count <= 4_096,
                      number(rows, offset + 40, UInt64.self) == UInt64(bytes.count),
                      number(rows, offset + 56, UInt64.self) == UInt64(bytes.count)
                else { throw Failure.invalid }
                actual[name] = try read(heap + (start - 2) * 4_096, bytes.count)
            }
            guard actual == expected else { throw Failure.invalid }
        }.value
    }

    static func verifyVHDXAPFSImageProperties(settings: BrowserSettings, root: URL) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("apfs-vhdx-fixture"))
        let observed = try await engine.observeSelection([directory], preventingMaterialization: true)
        guard let size = BlankDiskImageOptions.Size(rawValue: 80) else { throw Failure.invalid }
        let seed = try await RawDiskImageLayout.prepareNewAPFSVolume(.init(layout: .guidAPFS, size: size,
            volumeLabel: "Checked APFS", logicalSectorSize: .fourKiB), named: "APFS Guest.img", in: directory,
            observing: observed, excluding: [], using: engine)
        try require(await engine.performReceivedFile(seed).result.disposition == .succeeded, "Create an owned APFS guest fixture")
        let vhdx = try await makeFixedVHDX(from: seed.destination, using: engine)
        let listing = try await LocalFileSystem().boundedEntries(in: directory, within: directory)
        guard let row = listing.entries.first(where: { $0.url == vhdx }) else { throw Failure.invalid }
        try await verifyAPFSImageProperties(row, settings: settings,
            scratch: root.appendingPathComponent("app-apfs-vhdx-verification", isDirectory: true))
    }

    private static func verifyAPFSImageProperties(_ row: FileEntry, settings: BrowserSettings, scratch: URL?) async throws {
        let prior = try await Task.detached { try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) }.value
        let properties = FilePropertiesWindowController(settings: settings, diskImageVerificationDirectory: scratch, copyPaths: { _ in })
        guard let window = properties.window else { throw Failure.invalid }
        defer { window.close() }
        properties.show(urls: [row.url], diskImage: .init(entry: row, excludedCloudRoots: []))
        window.setFrameOrigin(.init(x: -12000, y: -12000))
        func button(_ name: String) -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: window).first { $0.name == name }
        }
        let vhdx = VHDXDiskImage.supports(row)
        let initial = vhdx ? "Check Metadata" : "Check Layout"
        try await wait("Show APFS image layout control") { !properties.model.isLoading && button(initial) != nil }
        try require(button(initial)?.accessibilityPerformPress() == true, "The initial image check did not run")
        if vhdx {
            try await wait("Offer the checked VHDX guest layout") { button("Check Guest Layout") != nil }
            try require(button("Check Guest Layout")?.accessibilityPerformPress() == true, "Check Guest Layout did not run")
        }
        try await wait("Offer the detached APFS verification") { button("Verify APFS") != nil }
        try require(button("Verify APFS")?.accessibilityPerformPress() == true, "Verify APFS did not run")
        try await wait("Show the successful macOS APFS check") {
            UIVerification.ownedAccessibilityTexts(in: window).contains("macOS verified this APFS image without warnings.")
        }
        let after = try await Task.detached { try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) }.value
        try require(after == prior, "The read-only APFS check changed the generated image")
        if let scratch {
            try require(FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty,
                "The APFS check left named temporary data")
        }
    }

    static func verifyBlankHFSImages(in browser: BrowserViewController, root: URL, appleMap: Bool = false) async throws {
        let action = #selector(BrowserViewController.createBlankDiskImage(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let layouts = appleMap
            ? [("HFS+ (Apple Partition Map)", "Mac Legacy.img", false), ("Case-sensitive HFS+ (APM)", "Mac Legacy Sensitive.img", true)]
            : [("HFS+ (volume only)", "Mac Standard.img", false), ("HFS+ Case-sensitive (GUID)", "Mac Sensitive.img", true)]
        for (choice, name, sensitive) in layouts {
            browser.focusBrowserContent()
            browser.renderFilePresentation(selection: [])
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Open the regular-file HFS image workflow")
            try await wait("Present the HFS image choices") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
            guard let sheet = browser.viewIfLoaded?.window?.attachedSheet, let content = sheet.contentView else {
                throw Failure.missingButton
            }
            let controls = UIVerification.viewTree(from: content)
            guard let layout = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Disk image layout" }),
                  let capacity = controls.compactMap({ $0 as? NSComboBox }).first(where: { $0.accessibilityLabel() == "Disk image capacity in MiB" }),
                  let filename = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Image filename" }),
                  let volume = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Volume name" }),
                  let select = layout.action, let create = find("Create Image", in: content) else { throw Failure.missingButton }
            layout.selectItem(withTitle: choice)
            NSApp.sendAction(select, to: layout.target, from: layout)
            capacity.stringValue = appleMap && sensitive ? "72" : "64"
            filename.stringValue = name
            if appleMap && sensitive {
                guard let reserve = controls.compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Unallocated space in MiB" }) else { throw Failure.missingButton }
                reserve.stringValue = "8"
            }
            volume.stringValue = "Bad/Label"
            volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
            try require(!create.isEnabled, "An invalid HFS label reached Create Image")
            volume.stringValue = "Traverse HFS Test"
            volume.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: volume))
            try require(create.isEnabled, "The native sheet refused a valid longer HFS name")
            create.performClick(nil)
            let output = directory.appendingPathComponent(name)
            try await wait("Publish and list the HFS image") {
                browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                    && browser.rowsByURL[output] != nil
            }
            guard let index = browser.rowsByURL[output], browser.displayedEntries.indices.contains(index) else { throw Failure.invalid }
            let listed = browser.displayedEntries[index]
            let report = try await RawDiskImageLayout.inspect(listed, excluding: [])
            guard let partition = report.partitions.first(where: { $0.hfsVolumeHeader != nil }), let hfs = partition.hfsVolumeHeader
            else { throw Failure.invalid }
            let expectedScheme: RawDiskImageLayout.Scheme = appleMap ? .applePartitionMap : sensitive ? .guid : .volumeOnly
            let expectedStart: UInt64 = appleMap ? 64 * 512 : sensitive ? 1 << 20 : 0
            try require(report.scheme == expectedScheme && partition.kind == (appleMap ? .appleHFS : .macOSExtended)
                && hfs.format == (sensitive ? .hfsX : .hfsPlus) && hfs.catalogComparison == (sensitive ? .caseSensitive : nil)
                && hfs.blockBytes == 4_096 && !hfs.reportsJournal && hfs.capacity == partition.bytes.count
                && partition.bytes.lowerBound == expectedStart
                && partition.bytes.upperBound.isMultiple(of: 4_096), "The saved HFS format or aligned extent was different")
            if appleMap {
                try require(report.partitions.first?.kind == .partitionMap && report.partitions.first?.bytes == 512..<expectedStart,
                    "The Apple partition map was missing its own protected extent")
                if sensitive {
                    try require(report.partitions.last?.kind == .freeSpace && report.partitions.last?.bytes == (64 << 20)..<(72 << 20)
                        && partition.bytes.upperBound == 64 << 20, "The reviewed Apple map free space was not preserved")
                } else {
                    try require(report.partitions.count == 2 && partition.bytes.upperBound == 64 << 20,
                        "The Apple map did not allocate the reviewed HFS extent")
                }
            }
        }
    }

    static func verifyDiskImageWithSelectedFiles(in browser: BrowserViewController, root: URL,
        format: BlankDiskImageOptions.IncludedFilesVolume, efi: Bool = false, asUDIF: Bool = false,
        fourKiB: Bool = false) async throws {
        let exFAT = format == .exFAT, fat16 = format == .fat16, optical = format == .opticalISO
        let fourKiBFAT32 = fourKiB && format == .fat32
        let hfs = format == .hfsPlus || format == .hfsX
        let ext4 = format == .ext4
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let files = [directory.appendingPathComponent("NOTES.TXT"),
                     directory.appendingPathComponent(hfs ? "alpha.txt" : "Résumé from the generated files.txt")]
        let bytes = [Data("Checked generated note.\n".utf8), Data(repeating: 0x41, count: 2_048)]
        let originalPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = originalPrompt }
        try await Task.detached {
            for (url, data) in zip(files, bytes) { try data.write(to: url, options: .withoutOverwriting) }
        }.value
        browser.loadLocation()
        try await wait("List the two generated image inputs") {
            !browser.isLoading && browser.orderingTask == nil && files.allSatisfy { browser.rowsByURL[$0] != nil }
        }
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.createDiskImageWithSelectedFiles(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        browser.renderFilePresentation(selection: Set(files))
        try require(browser.validateMenuItem(item), "The detached image action did not admit the two generated files")
        let stale = directory.appendingPathComponent("Stale.img")
        browser.operationNamePrompt = { _, _ in
            browser.renderFilePresentation(selection: [files[0]])
            return stale.lastPathComponent
        }
        try require(NSApp.sendAction(action, to: browser, from: item), "The stale selection case did not reach review")
        try await wait("Reject a changed image input selection") { browser.operationPreparationTask == nil && browser.operationTask == nil }
        try require(!FileManager.default.fileExists(atPath: stale.path), "A changed selection produced an image")
        browser.renderFilePresentation(selection: Set(files))
        browser.operationNamePrompt = nil
        try require(NSApp.sendAction(action, to: browser, from: item), "The normal populated image command did not dispatch")
        try await wait("Show the populated image sheet") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
        guard let chooser = browser.viewIfLoaded?.window?.attachedSheet, let sheet = chooser.contentView else { throw Failure.missingButton }
        let controls = UIVerification.viewTree(from: sheet)
        guard let layout = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Disk image layout" }),
              let capacity = controls.compactMap({ $0 as? NSComboBox }).first(where: { $0.accessibilityLabel() == "Disk image capacity in MiB" }),
              let field = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Image filename" }),
              let layoutAction = layout.action, let create = find("Create Image", in: sheet) else { throw Failure.missingButton }
        try require(layout.titleOfSelectedItem == "FAT32 (GUID)" && layout.item(withTitle: "Empty GUID map") == nil
            && layout.item(withTitle: "exFAT (GUID)") != nil && layout.item(withTitle: "FAT16 (volume only)") != nil
            && layout.item(withTitle: "FAT16 (GUID)") != nil,
            "The selected-file review did not offer the supported volume options")
        let chosenLayout: String = switch format {
        case .fat16: "FAT16 (volume only)"
        case .fat32: fourKiB ? "FAT32 (GUID)" : "FAT32 (volume only)"
        case .exFAT: fourKiB ? "exFAT (GUID)" : efi ? "EFI System + exFAT (GUID)" : "exFAT + FAT32 (MBR)"
        case .hfsPlus: "HFS+ (Apple Partition Map)"
        case .hfsX: "HFS+ Case-sensitive (GUID)"
        case .ext4: "ext4 (GUID)"
        case .opticalISO: "ISO 9660 / Joliet"
        }
        layout.selectItem(withTitle: chosenLayout)
        NSApp.sendAction(layoutAction, to: layout.target, from: layout)
        if optical {
            try require(capacity.isHidden && !create.isEnabled, "The optical layout should size itself and require a .iso filename")
        } else if efi {
            let minimum = BlankDiskImageOptions.Layout.guidEFIAndExFAT.minimumSizeMiB
            try require(capacity.stringValue == String(minimum), "The EFI layout did not suggest a usable starting capacity")
            guard let field = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "exFAT volume name" })
            else { throw Failure.missingButton }
            field.stringValue = "Data 🧭"
        } else if fourKiB {
            guard let size = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Logical sector size" }),
                  let action = size.action, !size.isHiddenOrHasHiddenAncestor else { throw Failure.missingButton }
            size.selectItem(withTitle: "4 KiB")
            NSApp.sendAction(action, to: size.target, from: size)
        } else if exFAT {
            guard let target = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Volume for selected files" }),
                  let action = target.action, target.titleOfSelectedItem == "FAT32" else { throw Failure.missingButton }
            target.selectItem(withTitle: "exFAT")
            NSApp.sendAction(action, to: target.target, from: target)
        }
        let output = directory.appendingPathComponent(optical ? "Files.iso" : asUDIF ? "Files.dmg" : "Files.img")
        field.stringValue = output.lastPathComponent
        let fourKiBImageMiB = fourKiBFAT32 ? 259 : 130
        if fourKiBFAT32 {
            capacity.stringValue = String(fourKiBImageMiB - 1)
            capacity.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: capacity))
            try require(!create.isEnabled, "The populated 4 KiB FAT32 image accepted too few logical sectors")
        }
        if !optical { capacity.stringValue = efi ? "327" : ext4 ? "400" : fourKiB ? String(fourKiBImageMiB) : exFAT ? "129" : "64" }
        capacity.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: capacity))
        try require(create.isEnabled, "The reviewed layout did not accept its generated filename and size")
        try await UIVerification.snapshot(chooser, to: root.appendingPathComponent("evidence/populated-image-choices.png"))
        create.performClick(nil)
        try await wait("Publish the selected files in the detached image") {
            browser.operationPreparationTask == nil && browser.operationTask == nil && !browser.isLoading
                && browser.lastRecoveryRecordID != nil && browser.rowsByURL[output] != nil
        }
        guard let index = browser.rowsByURL[output], browser.displayedEntries.indices.contains(index) else { throw Failure.invalid }
        let observed = try await RawDiskImageLayout.inspect(browser.displayedEntries[index], excluding: [])
        try require(observed.imageFormat == (asUDIF ? .udif : .raw), "The produced file used the wrong image format")
        if optical {
            try require(observed.scheme == .opticalDisc && observed.partitions.isEmpty
                && observed.opticalVolume?.name == "UNTITLED" && observed.opticalVolume?.capacity == 27 * 2_048,
                "The produced file did not contain the compact optical volume")
            let unchanged = await Task.detached {
                zip(files, bytes).allSatisfy { OperationAccessFixtureIO.readRegular($0, maximum: $1.count) == $1 }
            }.value
            try require(unchanged, "Creating the optical image changed a selected source")
            return
        }
        guard let first = observed.partitions.first else { throw Failure.invalid }
        if hfs {
            let sensitive = format == .hfsX
            let volume = sensitive ? first.hfsVolumeHeader : observed.partitions.last?.hfsVolumeHeader
            try require(observed.scheme == (sensitive ? .guid : .applePartitionMap)
                && volume?.format == (sensitive ? .hfsX : .hfsPlus)
                && volume?.catalogComparison == (sensitive ? .caseSensitive : nil)
                && volume?.reportsJournal == false,
                "The populated image did not have the reviewed HFS volume")
            let unchanged = await Task.detached {
                zip(files, bytes).allSatisfy { OperationAccessFixtureIO.readRegular($0, maximum: $1.count) == $1 }
            }.value
            try require(unchanged, "The HFS image operation changed a selected file")
            return
        }
        if ext4 {
            let volume = first.ext4Superblock
            try require(observed.scheme == .guid && observed.byteCount == 400 << 20 && observed.partitions.count == 1
                && first.kind == .linuxData && volume?.volumeLabel == "UNTITLED" && volume?.blockBytes == 4_096
                && volume?.capacity == UInt64(first.bytes.count) && volume?.reportsJournal == false,
                "The produced image did not contain the reviewed ext4 volume")
            let unchanged = await Task.detached {
                zip(files, bytes).allSatisfy { OperationAccessFixtureIO.readRegular($0, maximum: $1.count) == $1 }
            }.value
            try require(unchanged, "Creating the Linux image changed a selected file")
            return
        }
        if efi {
            try require(observed.scheme == .guid && observed.byteCount == 327 << 20 && observed.partitions.count == 2
                && first.kind == .efi && first.bytes.count == 260 << 20 && first.fat32BootRecord?.allocation?.checkedMirror == true
                && observed.partitions.last?.exFATBootRecord?.rootMetadata?.volumeLabel == "Data 🧭",
                "The EFI image did not publish the reviewed system and data partitions")
        } else if fourKiB {
            let label = fourKiBFAT32 ? first.fat32BootRecord?.volumeLabel : first.exFATBootRecord?.rootMetadata?.volumeLabel
            try require(observed.scheme == .guid && observed.logicalSectorBytes == 4_096
                && observed.byteCount == UInt64(fourKiBImageMiB << 20) && observed.partitions.count == 1
                && first.bytes == (1 << 20)..<UInt64((fourKiBImageMiB - 1) << 20) && label == "UNTITLED",
                "The produced raw image did not contain the reviewed 4 KiB volume")
        } else if exFAT {
            try require(observed.scheme == .masterBootRecord && observed.byteCount == 129 << 20 && observed.partitions.count == 2
                && first.exFATBootRecord?.rootMetadata?.volumeLabel == "UNTITLED"
                && observed.partitions.last?.fat32BootRecord?.allocation?.checkedMirror == true,
                "The selected files image lost one of its two checked volumes")
        } else {
            let boot = fat16 ? first.fat16BootRecord : first.fat32BootRecord
            try require(observed.scheme == .volumeOnly && observed.byteCount == 64 << 20
                && boot?.allocation?.checkedMirror == true, "The selected files image did not publish a valid checked FAT volume")
        }
        guard let data = efi ? observed.partitions.last : observed.partitions.first else { throw Failure.invalid }
        let start = data.bytes.lowerBound
        try await Task.detached {
            let image = try FileHandle(forReadingFrom: output)
            defer { try? image.close() }
            func read(_ offset: UInt64, _ count: Int) throws -> Data {
                try image.seek(toOffset: offset)
                guard let bytes = try image.read(upToCount: count), bytes.count == count else { throw Failure.invalid }
                return bytes
            }
            func value<T: FixedWidthInteger>(_ data: Data, _ index: Int, _ type: T.Type) -> UInt64 {
                UInt64(data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: T.self)) })
            }
            let boot = try read(start, 512)
            let payload: UInt64
            if exFAT {
                let sectorBytes: UInt64 = fourKiB ? 4_096 : 512
                let heap = start + value(boot, 88, UInt32.self) * sectorBytes, root = value(boot, 96, UInt32.self)
                guard root >= 2, UInt64(1) << UInt64(boot[108]) == sectorBytes else { throw Failure.invalid }
                let clusterBytes = sectorBytes << UInt64(boot[109])
                let rows = try read(heap + (root - 2) * clusterBytes, Int(clusterBytes))
                let name = Array("NOTES.TXT".utf16)
                guard let entry = stride(from: 96, to: rows.count - 96, by: 32).first(where: { offset in
                    rows[offset] == 0x85 && rows[offset + 35] == name.count
                        && name.indices.allSatisfy { value(rows, offset + 66 + $0 * 2, UInt16.self) == name[$0] }
                }), value(rows, entry + 52, UInt32.self) >= 2 else { throw Failure.invalid }
                payload = heap + (value(rows, entry + 52, UInt32.self) - 2) * clusterBytes
            } else {
                let sectorBytes = value(boot, 11, UInt16.self)
                guard sectorBytes == (fourKiB ? 4_096 : 512) else { throw Failure.invalid }
                let tableSectors = fat16 ? value(boot, 22, UInt16.self) : value(boot, 36, UInt32.self)
                let root = start + (value(boot, 14, UInt16.self) + 2 * tableSectors) * sectorBytes
                let rows = try read(root, 512)
                guard let entry = stride(from: 32, to: 512, by: 32).first(where: {
                    rows[$0..<($0 + 11)].elementsEqual("NOTES   TXT".utf8)
                }), value(rows, entry + 26, UInt16.self) >= (fat16 ? 2 : 3) else { throw Failure.invalid }
                let dataStart = fat16 ? root + value(boot, 17, UInt16.self) * 32 : root
                payload = dataStart + (value(rows, entry + 26, UInt16.self) - 2) * UInt64(boot[13]) * sectorBytes
            }
            try image.seek(toOffset: payload)
            guard try image.read(upToCount: bytes[0].count) == bytes[0],
                  try Data(contentsOf: files[0]) == bytes[0], try Data(contentsOf: files[1]) == bytes[1],
                  (try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600 else {
                throw Failure.invalid
            }
        }.value
    }

    static func verifyBinaryPropertyListCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let source = root.appendingPathComponent("source/Generated.plist")
        let linked = root.appendingPathComponent("source/Linked.plist")
        let bytes = try await Task.detached {
            let bytes = try PropertyListSerialization.data(fromPropertyList: ["System": "Generated 🧭", "Enabled": true],
                                                           format: .binary, options: 0)
            try bytes.write(to: source, options: .withoutOverwriting)
            try bytes.write(to: linked, options: .withoutOverwriting)
            try FileManager.default.linkItem(at: linked, to: root.appendingPathComponent("retained-link"))
            return bytes
        }.value
        browser.loadLocation()
        try await wait("List generated property lists") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[linked] != nil && browser.rowsByURL[source] != nil
        }
        workspace.setPreviewEnabled(true)
        defer { workspace.setPreviewEnabled(false) }
        browser.renderFilePresentation(selection: [source])
        workspace.preview.updateSelection(from: browser)
        try await wait("Render the checked XML copy offer") {
            workspace.preview.state == .previewing && find("Edit an XML Copy…", in: workspace.preview.view)?.isHidden == false
        }
        let text = UIVerification.viewTree(from: workspace.preview.view).compactMap { ($0 as? TextPreviewView)?.textView }.first
        try require(text?.string.contains("Generated 🧭") == true && text?.isEditable == false
            && workspace.preview.renderedURL == nil && !workspace.preview.canEditSource(from: browser),
            "An eligible binary property list should show read-only XML with a separate copy action")
        browser.renderFilePresentation(selection: [linked])
        workspace.preview.updateSelection(from: browser)
        try await wait("Render the linked property list without a copy offer") {
            workspace.preview.state == .previewing && find("Edit an XML Copy…", in: workspace.preview.view)?.isHidden != false
        }
        try require(OperationAccessFixtureIO.readRegular(source, maximum: 64 << 10) == bytes,
            "Rendering the copy offer modified the original")
    }
}
#endif
