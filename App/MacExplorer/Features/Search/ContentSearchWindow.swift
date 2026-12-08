import AppKit
import Search
import SwiftUI

@MainActor
final class ContentSearchModel: ObservableObject {
    let rootURL: URL
    let onOpenMatch: (URL, Int) -> Void

    @Published var query = ""
    @Published var caseSensitive = false
    @Published var useRegex = false
    @Published var isSearching = false
    @Published var hasSubmittedSearch = false
    @Published var matches: [ContentSearchMatch] = []
    @Published var summary = "Enter text to search inside files in this folder."
    @Published var errorMessage = ""

    private var task: Task<Void, Never>?
    private var searchGeneration = UUID()

    init(rootURL: URL, onOpenMatch: @escaping (URL, Int) -> Void) {
        self.rootURL = rootURL
        self.onOpenMatch = onOpenMatch
    }

    func runSearch() {
        task?.cancel()
        let token = UUID()
        searchGeneration = token
        errorMessage = ""
        let text = query.trimmingCharacters(in: .newlines)
        guard !text.isEmpty else {
            isSearching = false
            hasSubmittedSearch = false
            matches = []
            summary = "Enter text to search inside files in this folder."
            return
        }
        isSearching = true
        hasSubmittedSearch = true
        summary = "Searching “\(rootURL.lastPathComponent)”…"
        let opts = ContentSearchOptions(caseSensitive: caseSensitive, useRegex: useRegex)
        let root = rootURL
        task = Task { @MainActor [weak self] in
            do {
                let report = try await LocalContentSearch.search(query: text, in: root, options: opts)
                guard let self, self.searchGeneration == token, !Task.isCancelled else { return }
                self.matches = report.matches
                self.isSearching = false
                let suffix = report.truncated ? " (showing first \(report.matches.count))" : ""
                self.summary = "\(report.matches.count) match\(report.matches.count == 1 ? "" : "es") across \(report.scannedFiles) files\(suffix)."
            } catch is CancellationError {
                guard let self, self.searchGeneration == token else { return }
                self.isSearching = false
            } catch {
                guard let self, self.searchGeneration == token else { return }
                self.isSearching = false
                self.errorMessage = opts.useRegex
                    ? "That regular expression isn’t valid. Check brackets, quotes, or escape characters."
                    : "Search could not read this folder."
                self.summary = "Search could not complete."
            }
        }
    }

    func cancel() {
        searchGeneration = UUID()
        task?.cancel()
        task = nil
        if isSearching {
            isSearching = false
            summary = matches.isEmpty
                ? "Search cancelled."
                : "\(matches.count) match\(matches.count == 1 ? "" : "es") (cancelled)."
        }
    }
}

struct ContentSearchView: View {
    @ObservedObject var model: ContentSearchModel
    let onClose: () -> Void
    @FocusState private var queryFocused: Bool
    @State private var selectedMatchID: ContentSearchMatch.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Find in Folder Contents").interfaceFont(.title3.weight(.semibold))
                    Text(model.rootURL.path).interfaceFont(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if model.isSearching { ProgressView().controlSize(.small) }
                Button(model.isSearching ? "Cancel Search" : "Close") {
                    if model.isSearching { model.cancel() } else { onClose() }
                }
                .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                TextField("Search text or regex…", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .focused($queryFocused)
                    .onSubmit { model.runSearch() }
                Button(model.isSearching ? "Stop" : "Search") {
                    if model.isSearching { model.cancel() } else { model.runSearch() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }

            HStack(spacing: 14) {
                Toggle("Match Case", isOn: $model.caseSensitive)
                Toggle("Regular Expression", isOn: $model.useRegex)
                Spacer()
                Text(model.summary).interfaceFont(.caption).foregroundStyle(.secondary)
            }

            if !model.errorMessage.isEmpty {
                Text(model.errorMessage).interfaceFont(.caption).foregroundStyle(InterfaceStatusTone.error.textColor)
            }

            Divider()

            if model.hasSubmittedSearch && !model.isSearching && model.matches.isEmpty && model.errorMessage.isEmpty {
                ContentUnavailableView(
                    "No Matches Found",
                    systemImage: "magnifyingglass",
                    description: Text("No files in “\(model.rootURL.lastPathComponent)” matched “\(model.query)”.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.matches, selection: $selectedMatchID) { match in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(match.relativePath).interfaceFont(.callout.weight(.medium))
                            Spacer()
                            Text("Line \(match.lineNumber)").interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        Text(match.lineText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .tag(match.id)
                    .onTapGesture(count: 2) {
                        model.onOpenMatch(match.url, match.lineNumber)
                    }
                }
                .listStyle(.inset)
                .onKeyPress(.return) {
                    guard let id = selectedMatchID, let match = model.matches.first(where: { $0.id == id }) else {
                        return .ignored
                    }
                    model.onOpenMatch(match.url, match.lineNumber)
                    return .handled
                }
            }
        }
        .padding(16)
        .frame(minWidth: 580, minHeight: 440)
        .onAppear { queryFocused = true }
        .onDisappear { model.cancel() }
    }
}

@MainActor
final class ContentSearchWindowController: NSWindowController {
    init(rootURL: URL, settings: BrowserSettings?, onOpenMatch: @escaping (URL, Int) -> Void) {
        let model = ContentSearchModel(rootURL: rootURL, onOpenMatch: onOpenMatch)
        var closeHandler: (() -> Void)?
        let view = ContentSearchView(model: model) { closeHandler?() }
        let window = ToolWindowChrome.makeWindow(
            title: "Find in Folder Contents — \(rootURL.lastPathComponent)",
            size: NSSize(width: 640, height: 480),
            minimumSize: NSSize(width: 580, height: 440),
            content: InterfaceHostingController(rootView: view)
        )
        super.init(window: window)
        closeHandler = { [weak window] in window?.close() }
        ToolWindowChrome.install(in: window, settings: settings)
    }
    required init?(coder: NSCoder) { nil }
}
