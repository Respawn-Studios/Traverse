import AppKit
import Combine

/// One queued presentation update per window. File-operation ownership and
/// progress delivery remain in the application coordinator and its worker.
@MainActor
final class BrowserQueuePresentationController {
    private weak var workspace: BrowserWorkspaceController?
    private var observation: AnyCancellable?
    private var pending: Task<Void, Never>?
    private var ticket: UUID?
    private var presentedStructure: UUID?

    init(workspace: BrowserWorkspaceController) {
        self.workspace = workspace
        observation = workspace.primaryBrowser.operationCoordinator.transfers.$revision.sink { [weak self] _ in
            self?.schedule(refreshingStructure: false)
        }
    }

    func schedule(refreshingStructure: Bool = true) {
        if refreshingStructure { presentedStructure = nil }
        guard let workspace, workspace.isViewLoaded, !workspace.isClosing, ticket == nil else { return }
        let token = UUID()
        ticket = token
        // Published emits before assigning. Read the latest state on the next
        // actor turn and coalesce all revisions already waiting for this window.
        pending = Task { @MainActor [weak self] in
            guard let self, self.ticket == token, !Task.isCancelled else { return }
            self.ticket = nil
            self.pending = nil
            guard let workspace = self.workspace, !workspace.isClosing else { return }
            let structure = workspace.primaryBrowser.operationCoordinator.transfers.structureRevision
            let refreshStructure = self.presentedStructure != structure
            self.presentedStructure = structure
            // Clear the ticket first: a revision emitted during native rendering
            // must be able to schedule a subsequent refresh, not be lost.
            #if DEBUG
            self.beforeRefreshForVerification?()
            if refreshStructure && !workspace.isClosing { self.structuralRefreshesForVerification += 1 }
            #endif
            workspace.renderQueuedPresentation(refreshingStructure: refreshStructure)
        }
    }

    func cancel() {
        ticket = nil
        pending?.cancel()
        pending = nil
        presentedStructure = nil
    }

    #if DEBUG
    var beforeRefreshForVerification: (() -> Void)?
    private(set) var structuralRefreshesForVerification = 0
    var isPendingForVerification: Bool { ticket != nil }
    #endif
}
