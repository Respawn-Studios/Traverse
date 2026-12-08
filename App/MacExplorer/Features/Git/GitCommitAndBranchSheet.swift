import AppKit
import GitStorage
import SwiftUI

@MainActor
final class GitWriteSheetModel: ObservableObject {
    struct SelectedPreview: Equatable {
        let entry: GitFileStatusEntry
        let staged: Bool
    }

    let repositoryRoot: URL
    let onDidMutate: () -> Void

    @Published var entries: [GitFileStatusEntry] = []
    @Published var branches: [GitBranchSummary] = []
    @Published var commitMessage = ""
    @Published var amendLastCommit = false
    @Published var newBranchName = ""
    @Published var selectedPreview: SelectedPreview?
    @Published var previewDiffLines: [String] = []
    @Published var loadingDiff = false
    @Published var feedback = ""
    @Published var feedbackIsError = false
    @Published var busy = false
    @Published var pendingDiscard: GitFileStatusEntry?

    private var diffTask: Task<Void, Never>?

    var stagedEntries: [GitFileStatusEntry] { entries.filter(\.isStaged) }
    var unstagedEntries: [GitFileStatusEntry] { entries.filter(\.isUnstaged) }
    var currentBranchName: String { branches.first(where: \.isCurrent)?.name ?? "No commits yet" }
    var canCommit: Bool {
        !busy
            && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!stagedEntries.isEmpty || amendLastCommit)
    }

    init(repositoryRoot: URL, onDidMutate: @escaping () -> Void) {
        self.repositoryRoot = repositoryRoot
        self.onDidMutate = onDidMutate
    }

    func reload() {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                async let s = GitWriteOperations.structuredStatus(in: repositoryRoot)
                async let b = GitWriteOperations.listBranches(in: repositoryRoot)
                entries = try await s
                branches = try await b
                syncSelectionAfterReload()
            } catch {
                setFeedback(error.localizedDescription, isError: true)
            }
        }
    }

    func select(_ entry: GitFileStatusEntry, staged: Bool) {
        selectedPreview = SelectedPreview(entry: entry, staged: staged)
        loadPreviewDiff(entry: entry, staged: staged)
    }

    func toggleAmend(_ enabled: Bool) {
        amendLastCommit = enabled
        if enabled && commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task { @MainActor in
                if let last = await GitWriteOperations.lastCommitMessage(in: repositoryRoot),
                   commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    commitMessage = last
                }
            }
        }
    }

    func stageAll() { runOp { try await GitWriteOperations.stageAll(in: self.repositoryRoot) } }
    func unstageAll() { runOp { try await GitWriteOperations.unstageAll(in: self.repositoryRoot) } }
    func stage(_ entry: GitFileStatusEntry) { runOp { try await GitWriteOperations.stage(paths: [entry.path], in: self.repositoryRoot) } }
    func unstage(_ entry: GitFileStatusEntry) {
        let paths = [entry.path, entry.originalPath].compactMap { $0 }
        runOp { try await GitWriteOperations.unstage(paths: paths, in: self.repositoryRoot) }
    }
    func confirmDiscard(_ entry: GitFileStatusEntry) { pendingDiscard = entry }
    func executeDiscard(_ entry: GitFileStatusEntry) {
        pendingDiscard = nil
        runOp { try await GitWriteOperations.discardChanges(relativePath: entry.path, untracked: entry.isUntracked, in: self.repositoryRoot) }
    }
    func stashPush() { runOp { try await GitWriteOperations.stashPush(in: self.repositoryRoot) } }
    func stashPop() { runOp { try await GitWriteOperations.stashPop(in: self.repositoryRoot) } }
    func pull() { runOp { try await GitWriteOperations.pull(in: self.repositoryRoot) } }
    func push() { runOp { try await GitWriteOperations.push(in: self.repositoryRoot) } }

    func commit() {
        let message = commitMessage
        let amend = amendLastCommit
        runOp {
            let result = try await GitWriteOperations.commit(message: message, amend: amend, in: self.repositoryRoot)
            self.commitMessage = ""
            self.amendLastCommit = false
            return result
        }
    }

    func checkout(_ branch: String) {
        runOp { try await GitWriteOperations.checkoutBranch(branch, in: self.repositoryRoot) }
    }

    func createBranch() {
        let name = newBranchName
        runOp {
            let result = try await GitWriteOperations.createBranch(name, in: self.repositoryRoot)
            self.newBranchName = ""
            return result
        }
    }

    private func syncSelectionAfterReload() {
        if let current = selectedPreview {
            let stillPresent = current.staged
                ? stagedEntries.first(where: { $0.path == current.entry.path })
                : unstagedEntries.first(where: { $0.path == current.entry.path })
            if let match = stillPresent {
                selectedPreview = SelectedPreview(entry: match, staged: current.staged)
                loadPreviewDiff(entry: match, staged: current.staged)
                return
            }
        }
        if let firstUnstaged = unstagedEntries.first {
            select(firstUnstaged, staged: false)
        } else if let firstStaged = stagedEntries.first {
            select(firstStaged, staged: true)
        } else {
            selectedPreview = nil
            previewDiffLines = []
        }
    }

    private func loadPreviewDiff(entry: GitFileStatusEntry, staged: Bool) {
        diffTask?.cancel()
        loadingDiff = true
        let root = repositoryRoot
        diffTask = Task { @MainActor [weak self] in
            do {
                let raw = try await GitWriteOperations.diff(for: entry.path, staged: staged, untracked: entry.isUntracked, in: root)
                guard !Task.isCancelled, let self else { return }
                let lines = raw.components(separatedBy: "\n")
                self.previewDiffLines = Array(lines.prefix(600))
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.previewDiffLines = ["Unable to load diff: \(error.localizedDescription)"]
            }
            self?.loadingDiff = false
        }
    }

    private func runOp(_ operation: @escaping @MainActor () async throws -> GitWriteResult) {
        guard !busy else { return }
        busy = true
        feedback = ""
        Task { @MainActor in
            do {
                let result = try await operation()
                setFeedback(result.summary, isError: false)
                onDidMutate()
                entries = (try? await GitWriteOperations.structuredStatus(in: repositoryRoot)) ?? entries
                branches = (try? await GitWriteOperations.listBranches(in: repositoryRoot)) ?? branches
                syncSelectionAfterReload()
            } catch {
                setFeedback(error.localizedDescription, isError: true)
            }
            busy = false
        }
    }

    private func setFeedback(_ text: String, isError: Bool) {
        feedback = text
        feedbackIsError = isError
    }
}

struct GitCommitAndBranchView: View {
    @ObservedObject var model: GitWriteSheetModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top Header & Sync Bar
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("Git Workbench")
                            .interfaceFont(.title3.weight(.semibold))
                        Label(model.currentBranchName, systemImage: "arrow.triangle.branch")
                            .interfaceFont(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(model.repositoryRoot.path)
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("Refresh") { model.reload() }.disabled(model.busy)
                Button("Stash") { model.stashPush() }.disabled(model.busy)
                Button("Pop") { model.stashPop() }.disabled(model.busy)
                Button("Pull") { model.pull() }.disabled(model.busy)
                Button("Push") { model.push() }.disabled(model.busy)
                Button("Close", action: onClose).keyboardShortcut(.cancelAction)
            }

            Divider()

            // Resizable 2-Column Staging & Diff Workbench
            HSplitView {
                // Left Column: Staged + Unstaged + Commit Composer
                VStack(alignment: .leading, spacing: 10) {
                    fileSection(
                        title: "Staged Changes",
                        entries: model.stagedEntries,
                        staged: true,
                        emptyText: "No staged files.",
                        actionTitle: "Unstage All",
                        actionEnabled: !model.stagedEntries.isEmpty,
                        action: model.unstageAll
                    )

                    fileSection(
                        title: "Unstaged Changes",
                        entries: model.unstagedEntries,
                        staged: false,
                        emptyText: "Working tree is clean.",
                        actionTitle: "Stage All",
                        actionEnabled: !model.unstagedEntries.isEmpty,
                        action: model.stageAll
                    )

                    Divider()

                    // Commit Composer
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Commit Message").interfaceFont(.headline)
                            Spacer()
                            Toggle("Amend", isOn: Binding(
                                get: { model.amendLastCommit },
                                set: { model.toggleAmend($0) }
                            ))
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .disabled(model.busy || model.branches.isEmpty)
                        }
                        TextField("Summary of changes…", text: $model.commitMessage, axis: .vertical)
                            .lineLimit(2...5)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Text("⌘Return to commit")
                                .interfaceFont(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(model.amendLastCommit ? "Amend Commit" : "Commit") { model.commit() }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.return, modifiers: .command)
                                .disabled(!model.canCommit)
                        }
                    }
                }
                .padding(.trailing, 10)
                .frame(minWidth: 290, idealWidth: 340, maxWidth: 460)

                // Right Column: Inline Colorized Diff Viewer
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if let sel = model.selectedPreview {
                            Text(sel.entry.path)
                                .interfaceFont(.callout.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(sel.staged ? "Staged" : "Working Tree")
                                .interfaceFont(.caption.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((sel.staged ? Color.green : Color.orange).opacity(0.16), in: Capsule())
                                .foregroundStyle(sel.staged ? InterfaceStatusTone.success.textColor : InterfaceStatusTone.warning.textColor)
                        } else {
                            Text("Diff Preview")
                                .interfaceFont(.callout.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.loadingDiff { ProgressView().controlSize(.small) }
                    }

                    if model.previewDiffLines.isEmpty {
                        ContentUnavailableView(
                            model.entries.isEmpty ? "Working tree is clean" : "Select a file to inspect its diff",
                            systemImage: "doc.text.magnifyingglass"
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)))
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(model.previewDiffLines.enumerated()), id: \.offset) { _, line in
                                    diffLineRow(line)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)))
                    }
                }
                .padding(.leading, 10)
                .frame(minWidth: 340, maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Branches Bar
            HStack(spacing: 10) {
                Text("Branches").interfaceFont(.callout.weight(.semibold))
                if model.branches.isEmpty {
                    Text("No branches yet (make an initial commit).")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(model.branches) { branch in
                                Button {
                                    if !branch.isCurrent { model.checkout(branch.name) }
                                } label: {
                                    HStack(spacing: 4) {
                                        if branch.isCurrent {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.caption)
                                        }
                                        Text(branch.name).interfaceFont(.caption)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(branch.isCurrent ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.08), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(model.busy)
                            }
                        }
                    }
                }
                Spacer(minLength: 8)
                TextField("New branch…", text: $model.newBranchName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
                    .onSubmit { model.createBranch() }
                Button("Create & Switch") { model.createBranch() }
                    .disabled(model.busy || model.newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !model.feedback.isEmpty {
                Text(model.feedback)
                    .interfaceFont(.caption)
                    .foregroundStyle(model.feedbackIsError ? InterfaceStatusTone.error.textColor : InterfaceStatusTone.success.textColor)
            }
        }
        .padding(16)
        .frame(minWidth: 720, minHeight: 460)
        .onAppear { model.reload() }
        .alert(
            "Discard Changes?",
            isPresented: Binding(get: { model.pendingDiscard != nil }, set: { if !$0 { model.pendingDiscard = nil } }),
            presenting: model.pendingDiscard
        ) { entry in
            Button("Cancel", role: .cancel) { model.pendingDiscard = nil }
            Button("Discard", role: .destructive) { model.executeDiscard(entry) }
        } message: { entry in
            Text(entry.isUntracked
                 ? "Permanently remove untracked file “\(entry.path)”?"
                 : "Revert all unstaged changes in “\(entry.path)”? This cannot be undone.")
        }
    }

    @ViewBuilder
    private func fileSection(
        title: String,
        entries: [GitFileStatusEntry],
        staged: Bool,
        emptyText: String,
        actionTitle: String,
        actionEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(title) (\(entries.count))").interfaceFont(.headline)
                Spacer()
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .disabled(model.busy || !actionEnabled)
            }
            if entries.isEmpty {
                Text(emptyText)
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in
                            let isSelected = model.selectedPreview?.entry.path == entry.path && model.selectedPreview?.staged == staged
                            let badge = staged ? entry.stagedBadge : entry.unstagedBadge
                            let tone = badgeColor(badge)
                            HStack(spacing: 6) {
                                Text(badge)
                                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                                    .foregroundStyle(tone)
                                    .frame(width: 18, height: 16)
                                    .background(tone.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                                Text(entry.path)
                                    .interfaceFont(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if staged {
                                    Button { model.unstage(entry) } label: {
                                        Image(systemName: "minus.circle")
                                    }
                                    .buttonStyle(.plain)
                                    .help("Unstage file")
                                    .disabled(model.busy)
                                } else {
                                    Button { model.confirmDiscard(entry) } label: {
                                        Image(systemName: "arrow.uturn.backward.circle")
                                            .foregroundStyle(InterfaceStatusTone.error.textColor)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Discard changes")
                                    .disabled(model.busy)
                                    Button { model.stage(entry) } label: {
                                        Image(systemName: "plus.circle")
                                            .foregroundStyle(InterfaceStatusTone.success.textColor)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Stage file")
                                    .disabled(model.busy)
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                            .contentShape(Rectangle())
                            .onTapGesture { model.select(entry, staged: staged) }
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 84, maxHeight: 150)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.35)))
            }
        }
    }

    private func badgeColor(_ badge: String) -> Color {
        switch badge {
        case "A", "?": return InterfaceStatusTone.success.textColor
        case "D", "U": return InterfaceStatusTone.error.textColor
        case "R", "C": return Color.accentColor
        default: return InterfaceStatusTone.warning.textColor
        }
    }

    @ViewBuilder
    private func diffLineRow(_ line: String) -> some View {
        let isAdded = line.hasPrefix("+") && !line.hasPrefix("+++")
        let isRemoved = line.hasPrefix("-") && !line.hasPrefix("---")
        let isHunk = line.hasPrefix("@@")
        let bg: Color = isAdded ? Color.green.opacity(0.16)
            : isRemoved ? Color.red.opacity(0.16)
            : isHunk ? Color.accentColor.opacity(0.12)
            : .clear
        let fg: Color = isAdded ? InterfaceStatusTone.success.textColor
            : isRemoved ? InterfaceStatusTone.error.textColor
            : isHunk ? Color.accentColor
            : .primary
        Text(line.isEmpty ? " " : line)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 1)
            .background(bg)
            .textSelection(.enabled)
    }
}

@MainActor
final class GitCommitAndBranchWindowController: NSWindowController {
    init(repositoryRoot: URL, settings: BrowserSettings?, onDidMutate: @escaping () -> Void) {
        let model = GitWriteSheetModel(repositoryRoot: repositoryRoot, onDidMutate: onDidMutate)
        var closeHandler: (() -> Void)?
        let view = GitCommitAndBranchView(model: model) { closeHandler?() }
        let window = ToolWindowChrome.makeWindow(
            title: "Git — \(repositoryRoot.lastPathComponent)",
            size: NSSize(width: 860, height: 560),
            minimumSize: NSSize(width: 720, height: 460),
            content: InterfaceHostingController(rootView: view)
        )
        super.init(window: window)
        closeHandler = { [weak window] in window?.close() }
        ToolWindowChrome.install(in: window, settings: settings)
    }
    required init?(coder: NSCoder) { nil }
}
