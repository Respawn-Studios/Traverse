import AppKit
import os
import SwiftUI

/// Lightweight, non-blocking script runner & quick command panel for Traverse Editor.
/// Runs explicit user-triggered scripts/commands via `Process` (no shell injection on file paths).
@MainActor
final class EditorQuickRunnerModel: ObservableObject {
    private static let maximumOutputBytes = 512 * 1024

    let fileURL: URL?
    let workingDirectory: URL
    let preferredTerminal: ExternalTerminalApp

    @Published var output = ""
    @Published var customCommand = ""
    @Published var isRunning = false
    @Published var exitStatus: Int32?

    private var activeRunID = UUID()
    private nonisolated(unsafe) var runningProcess: Process?
    private nonisolated(unsafe) var activePipe: Pipe?
    private let ioQueue = DispatchQueue(label: "com.respawnstudios.traverse.quickrunner.io", qos: .utility)

    init(fileURL: URL?, workingDirectory: URL, preferredTerminal: ExternalTerminalApp) {
        self.fileURL = fileURL
        self.workingDirectory = workingDirectory
        self.preferredTerminal = preferredTerminal
    }

    deinit {
        activePipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = runningProcess, proc.isRunning {
            proc.terminate()
        }
    }

    var detectedInterpreter: (executable: String, arguments: [String], label: String)? {
        guard let fileURL else { return nil }
        switch fileURL.pathExtension.lowercased() {
        case "py": return ("/usr/bin/env", ["python3", fileURL.path], "Python 3")
        case "swift": return ("/usr/bin/env", ["swift", fileURL.path], "Swift")
        case "sh", "bash": return ("/bin/bash", [fileURL.path], "Bash")
        case "zsh": return ("/bin/zsh", [fileURL.path], "Zsh")
        case "js", "mjs": return ("/usr/bin/env", ["node", fileURL.path], "Node.js")
        case "rb": return ("/usr/bin/env", ["ruby", fileURL.path], "Ruby")
        default: return nil
        }
    }

    func runCurrentFile() {
        guard let runner = detectedInterpreter else {
            output = "No built-in runner for this file type. Enter a shell command below."
            return
        }
        launch(executable: runner.executable, arguments: runner.arguments, banner: "$ \(runner.label) \(fileURL?.lastPathComponent ?? "")\n")
    }

    func runCustomCommand() {
        let cmd = customCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        launch(executable: "/bin/zsh", arguments: ["-lc", cmd], banner: "$ \(cmd)\n")
    }

    func stop() {
        let wasRunning = isRunning
        activeRunID = UUID()
        activePipe?.fileHandleForReading.readabilityHandler = nil
        activePipe = nil
        if let proc = runningProcess {
            proc.terminationHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
            runningProcess = nil
        }
        if wasRunning {
            output += "\n[Stopped by user]\n"
        }
        isRunning = false
    }

    func openInExternalTerminal() {
        let appURL: URL
        if let bundleID = preferredTerminal.bundleIdentifier,
           let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            appURL = resolved
        } else {
            appURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([workingDirectory], withApplicationAt: appURL, configuration: config)
    }

    private func launch(executable: String, arguments: [String], banner: String) {
        // Cancel any prior run cleanly without appending a spurious "[Stopped by user]" to the new banner.
        activePipe?.fileHandleForReading.readabilityHandler = nil
        activePipe = nil
        if let oldProc = runningProcess {
            oldProc.terminationHandler = nil
            if oldProc.isRunning { oldProc.terminate() }
            runningProcess = nil
        }

        let runID = UUID()
        activeRunID = runID
        output = banner
        exitStatus = nil
        isRunning = true

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = workingDirectory
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        runningProcess = proc
        activePipe = pipe

        final class StreamCollector: @unchecked Sendable {
            let lock = OSAllocatedUnfairLock()
            var totalBytes = 0
            var pending = ""
            var truncatedNoticeSent = false
            var flushScheduled = false
        }
        let collector = StreamCollector()
        let maxBytes = Self.maximumOutputBytes

        @Sendable func flushNow(finalExitCode: Int32?) {
            let chunk: String = collector.lock.withLock {
                collector.flushScheduled = false
                let out = collector.pending
                collector.pending.removeAll(keepingCapacity: true)
                return out
            }
            Task { @MainActor [weak self] in
                guard let self, self.activeRunID == runID else { return }
                if !chunk.isEmpty {
                    self.output += chunk
                }
                if let code = finalExitCode {
                    self.exitStatus = code
                    self.isRunning = false
                    self.runningProcess = nil
                    self.activePipe = nil
                }
            }
        }

        do {
            try proc.run()
        } catch {
            output += "Failed to launch: \(error.localizedDescription)\n"
            isRunning = false
            runningProcess = nil
            activePipe = nil
            return
        }

        // Single dedicated serial queue drains the pipe sequentially until EOF (zero FileHandle race).
        ioQueue.async { [weak self] in
            let handle = pipe.fileHandleForReading
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                let shouldSchedule: Bool = collector.lock.withLock {
                    if collector.totalBytes >= maxBytes {
                        if !collector.truncatedNoticeSent {
                            collector.truncatedNoticeSent = true
                            collector.pending += "\n[Output truncated at 512 KiB]\n"
                            if !collector.flushScheduled {
                                collector.flushScheduled = true
                                return true
                            }
                        }
                        return false
                    }
                    let remaining = maxBytes - collector.totalBytes
                    let slice = data.count <= remaining ? data : data.prefix(remaining)
                    collector.totalBytes += slice.count
                    collector.pending += String(decoding: slice, as: UTF8.self)
                    if !collector.flushScheduled {
                        collector.flushScheduled = true
                        return true
                    }
                    return false
                }
                if shouldSchedule {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(45)) {
                        flushNow(finalExitCode: nil)
                    }
                }
            }
            proc.waitUntilExit()
            let code = proc.terminationStatus
            _ = self // keep weak capture semantics explicit
            flushNow(finalExitCode: code)
        }
    }
}

struct EditorQuickRunnerView: View {
    @ObservedObject var model: EditorQuickRunnerModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick Runner & Console").interfaceFont(.headline)
                    Text(model.workingDirectory.path)
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if let code = model.exitStatus {
                    Text(code == 0 ? "Exit 0" : "Exit \(code)")
                        .interfaceFont(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background((code == 0 ? Color.green : Color.red).opacity(0.18), in: Capsule())
                        .foregroundStyle(code == 0 ? .green : .red)
                }
                if model.isRunning {
                    Button("Stop") { model.stop() }
                } else if let runner = model.detectedInterpreter {
                    Button("Run \(runner.label)") { model.runCurrentFile() }
                        .buttonStyle(.borderedProminent)
                }
                Button("Terminal") { model.openInExternalTerminal() }
                Button("Close", action: onClose).keyboardShortcut(.cancelAction)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(model.output.isEmpty ? "Ready." : model.output)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                        Color.clear.frame(height: 1).id("quick-runner-bottom")
                    }
                }
                .onChange(of: model.output.count) { _, _ in
                    proxy.scrollTo("quick-runner-bottom", anchor: .bottom)
                }
            }
            .frame(minHeight: 220)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))

            HStack(spacing: 8) {
                TextField("Run shell command in this folder…", text: $model.customCommand)
                    .font(.system(.callout, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.runCustomCommand() }
                Button("Run") { model.runCustomCommand() }
                    .disabled(model.isRunning || model.customCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(minWidth: 580, minHeight: 340)
        .onDisappear { model.stop() }
    }
}

@MainActor
final class EditorQuickRunnerWindowController: NSWindowController {
    let model: EditorQuickRunnerModel
    init(fileURL: URL?, workingDirectory: URL, settings: BrowserSettings?) {
        let model = EditorQuickRunnerModel(
            fileURL: fileURL,
            workingDirectory: workingDirectory,
            preferredTerminal: settings?.preferredTerminalApp ?? .automatic
        )
        self.model = model
        var closeHandler: (() -> Void)?
        let view = EditorQuickRunnerView(model: model) { closeHandler?() }
        let window = ToolWindowChrome.makeWindow(
            title: "Quick Runner — \(fileURL?.lastPathComponent ?? workingDirectory.lastPathComponent)",
            size: NSSize(width: 640, height: 380),
            minimumSize: NSSize(width: 500, height: 280),
            content: InterfaceHostingController(rootView: view)
        )
        super.init(window: window)
        closeHandler = { [weak window] in window?.close() }
        ToolWindowChrome.install(in: window, settings: settings)
    }
    required init?(coder: NSCoder) { nil }
}
