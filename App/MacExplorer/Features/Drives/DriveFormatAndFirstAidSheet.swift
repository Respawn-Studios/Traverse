import AppKit
import LocalStorage
import SwiftUI

/// Native Traverse Quick Format & First Aid (Verify / Repair) sheet backed by `/usr/sbin/diskutil`
/// and protected by `DiskMutationGuard` (hard-blocking internal/boot/system/protected disks).
struct DriveFormatAndFirstAidView: View {
    let target: DiskMutationTarget
    let currentName: String
    let onDidComplete: () -> Void
    let onClose: () -> Void
    var onWorkingChanged: ((Bool) -> Void)? = nil

    @State private var selectedFormat: TraverseDiskFormat = .apfs
    @State private var selectedScheme: TraversePartitionScheme = .gpt
    @State private var newName: String = ""
    @State private var confirmationText: String = ""
    @State private var wholeDiskErase: Bool = false
    @State private var firstAidMode: VolumeFirstAid.Mode = .verifyVolume
    @State private var isWorking = false
    @State private var consoleLog = ""
    @State private var statusBanner = ""
    @State private var statusIsError = false

    private var mutationRefusal: String? {
        do {
            try DiskMutationGuard.requireDestructiveMutationAllowed(target)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var isWholeDisk: Bool {
        target.bsdDevice.range(of: #"^disk\d+$"#, options: .regularExpression) != nil
    }

    private var availableFirstAidModes: [VolumeFirstAid.Mode] {
        isWholeDisk ? [.verifyDisk, .repairDisk] : [.verifyVolume, .repairVolume]
    }

    private var volumeNameError: String? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            _ = try DiskMutationGuard.validateVolumeName(trimmed, format: selectedFormat)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var canFormat: Bool {
        !isWorking && mutationRefusal == nil && volumeNameError == nil
            && !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && confirmationText.trimmingCharacters(in: .whitespacesAndNewlines) == currentName
    }

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick Format & First Aid")
                        .interfaceFont(.title3.weight(.semibold))
                    Text("\(currentName) (\(target.bsdDevice))")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isWorking { ProgressView().controlSize(.small) }
                Button("Close", action: onClose).keyboardShortcut(.cancelAction).disabled(isWorking)
            }

            Divider()

            // Native First Aid (safe on all drives)
            VStack(alignment: .leading, spacing: 8) {
                Text("First Aid (Verify & Repair)").interfaceFont(.headline)
                HStack(spacing: 8) {
                    Picker("Action", selection: $firstAidMode) {
                        ForEach(availableFirstAidModes) { m in Text(m.rawValue).tag(m) }
                    }
                    .labelsHidden()
                    Button("Run First Aid") { runFirstAid() }
                        .disabled(isWorking)
                }
            }

            Divider()

            // Native Quick Format (strictly guarded)
            VStack(alignment: .leading, spacing: 8) {
                Text("Quick Format").interfaceFont(.headline)
                if let refusal = mutationRefusal {
                    Text(refusal)
                        .interfaceFont(.callout)
                        .foregroundStyle(InterfaceStatusTone.error.textColor)
                } else {
                    HStack(spacing: 10) {
                        TextField("New volume name", text: $newName)
                            .textFieldStyle(.roundedBorder)
                        Picker("Format", selection: $selectedFormat) {
                            ForEach(TraverseDiskFormat.allCases) { f in Text(f.displayName).tag(f) }
                        }
                        .frame(width: 220)
                    }
                    if let nameErr = volumeNameError {
                        Text(nameErr)
                            .interfaceFont(.caption)
                            .foregroundStyle(InterfaceStatusTone.error.textColor)
                    }
                    if isWholeDisk {
                        Text("Whole-disk erase will rewrite the partition map on \(target.bsdDevice).")
                            .interfaceFont(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Partition Scheme", selection: $selectedScheme) {
                            ForEach(TraversePartitionScheme.allCases) { s in Text(s.displayName).tag(s) }
                        }
                    } else {
                        Text("Volume erase formats only partition \(target.bsdDevice). Select the parent disk to rewrite the partition map.")
                            .interfaceFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        TextField("Type “\(currentName)” to confirm erase", text: $confirmationText)
                            .textFieldStyle(.roundedBorder)
                        Button("Quick Format") { runQuickFormat() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .disabled(!canFormat)
                    }
                }
            }

            if !consoleLog.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(consoleLog)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .id("logBottom")
                    }
                    .frame(height: 130)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    .onChange(of: consoleLog) { _, _ in
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
            }

            if !statusBanner.isEmpty {
                Text(statusBanner)
                    .interfaceFont(.caption)
                    .foregroundStyle(statusIsError ? InterfaceStatusTone.error.textColor : InterfaceStatusTone.success.textColor)
            }
        }
        .padding(18)
        }
        .frame(minWidth: 520, idealWidth: 580, maxWidth: 680)
        .interactiveDismissDisabled(isWorking)
        .onChange(of: isWorking) { _, working in
            onWorkingChanged?(working)
        }
        .onAppear {
            if newName.isEmpty { newName = currentName }
            wholeDiskErase = isWholeDisk
            firstAidMode = isWholeDisk ? .verifyDisk : .verifyVolume
        }
    }

    private func runFirstAid() {
        isWorking = true
        consoleLog = "Running diskutil \(firstAidMode.rawValue) on \(target.bsdDevice)…\n"
        statusBanner = ""
        let mode = firstAidMode
        let device = target.bsdDevice
        Task { @MainActor in
            do {
                let result = try await VolumeFirstAid.run(bsdDevice: device, mode: mode) { chunk in
                    Task { @MainActor in consoleLog += chunk }
                }
                statusIsError = !result.succeeded
                statusBanner = result.succeeded ? "First Aid completed with no errors." : "First Aid reported exit code \(result.exitCode)."
                onDidComplete()
            } catch {
                statusIsError = true
                statusBanner = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func runQuickFormat() {
        isWorking = true
        consoleLog = "Formatting \(target.bsdDevice) as \(selectedFormat.rawValue)…\n"
        statusBanner = ""
        let format = selectedFormat
        let scheme = selectedScheme
        let name = newName
        let whole = wholeDiskErase
        Task { @MainActor in
            do {
                let result: DiskOperationOutput
                if whole {
                    result = try await VolumeFormatOperations.quickFormatWholeDisk(
                        target: target, format: format, scheme: scheme, newName: name
                    ) { chunk in Task { @MainActor in consoleLog += chunk } }
                } else {
                    result = try await VolumeFormatOperations.quickFormatVolume(
                        target: target, format: format, newName: name
                    ) { chunk in Task { @MainActor in consoleLog += chunk } }
                }
                statusIsError = !result.succeeded
                statusBanner = result.succeeded ? "Formatted “\(name)” successfully." : "Format failed (exit \(result.exitCode))."
                if result.succeeded {
                    confirmationText = ""
                    onDidComplete()
                }
            } catch {
                statusIsError = true
                statusBanner = error.localizedDescription
            }
            isWorking = false
        }
    }
}

/// Presents `DriveFormatAndFirstAidView` in a centered native tool window (used from This Mac right-click).
@MainActor
final class DriveFormatAndFirstAidWindowController: NSWindowController, NSWindowDelegate {
    private static var activeControllers: [ObjectIdentifier: DriveFormatAndFirstAidWindowController] = [:]
    private var isWorking = false

    static func present(target: DiskMutationTarget, currentName: String,
                        settings: BrowserSettings?, owner: NSWindow?,
                        onDidComplete: @escaping () -> Void) {
        let controller = DriveFormatAndFirstAidWindowController(
            target: target, currentName: currentName, settings: settings, owner: owner, onDidComplete: onDidComplete
        )
        activeControllers[ObjectIdentifier(controller)] = controller
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init(target: DiskMutationTarget, currentName: String,
                 settings: BrowserSettings?, owner: NSWindow?,
                 onDidComplete: @escaping () -> Void) {
        var closeWindow: (() -> Void)?
        var setWorking: ((Bool) -> Void)?
        let view = DriveFormatAndFirstAidView(
            target: target,
            currentName: currentName,
            onDidComplete: onDidComplete,
            onClose: { closeWindow?() },
            onWorkingChanged: { setWorking?($0) }
        )
        let size = NSSize(width: 580, height: 470)
        let window = ToolWindowChrome.makeWindow(
            title: "Quick Format & First Aid",
            size: size,
            minimumSize: NSSize(width: 520, height: 380),
            content: InterfaceHostingController(rootView: view),
            styleMask: [.titled, .closable, .resizable]
        )
        super.init(window: window)
        closeWindow = { [weak window] in window?.performClose(nil) }
        setWorking = { [weak self] working in self?.isWorking = working }
        window.delegate = self
        ToolWindowChrome.install(in: window, settings: settings)
        ToolWindowChrome.position(window, relativeTo: owner ?? NSApp.keyWindow ?? NSApp.mainWindow)
    }

    required init?(coder: NSCoder) { nil }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        !isWorking
    }

    func windowWillClose(_ notification: Notification) {
        Self.activeControllers.removeValue(forKey: ObjectIdentifier(self))
    }
}
