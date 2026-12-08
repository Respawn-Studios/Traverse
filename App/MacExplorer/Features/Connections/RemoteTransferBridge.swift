import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import FileOperations
import Foundation

/// Describes a remote/cloud drag or clipboard export without coupling source and receiver types.
struct RemoteTransferDescriptor: Sendable {
    let providerName: String
    let itemCount: Int
    let includesFolders: Bool
}

/// Implemented by any remote or cloud tab that can export selected items to local disk or another provider.
@MainActor
protocol RemoteTransferSource: AnyObject {
    var transferProviderID: String { get }
    var transferProviderName: String { get }
    var transferHostBrowser: BrowserViewController? { get }
    func clearTransferNotice()
    func canExportSelectedItems() -> RemoteTransferDescriptor?
    /// Streams selected items into an isolated `0o700` spool directory under `ManagedCloudCache`.
    func exportSelectedItems(into jobID: UUID, progress: @escaping @MainActor (String) -> Void) async throws -> [URL]
}

extension RemoteTransferSource {
    var transferHostBrowser: BrowserViewController? { nil }
    func clearTransferNotice() {}
}

/// Implemented by any remote or cloud tab that can accept local or cross-provider staged files.
@MainActor
protocol RemoteTransferReceiver: AnyObject {
    var transferProviderID: String { get }
    var transferProviderName: String { get }
    var transferHostBrowser: BrowserViewController? { get }
    func clearTransferNotice()
    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool
    /// Uploads staged local URLs in a verified batch, invoking `onComplete` once finished/cancelled so the spool can be cleaned.
    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool
}

extension RemoteTransferReceiver {
    var transferHostBrowser: BrowserViewController? { nil }
    func clearTransferNotice() {}
}

/// Universal O(N) cross-provider transfer bridge backed by `ManagedCloudCache.transfersURL`.
/// Replaces O(N^2) pairwise drag switchboards so ANY remote/cloud provider can transfer
/// to/from ANY other remote/cloud provider with streaming staging and deterministic cleanup.
@MainActor
final class RemoteTransferBridge {
    static let shared = RemoteTransferBridge()
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private init() {}

    func canTransfer(from source: any RemoteTransferSource, to receiver: any RemoteTransferReceiver, intoFolderRow: Int?) -> Bool {
        guard let descriptor = source.canExportSelectedItems() else { return false }
        return receiver.canAcceptStagedTransfer(
            fileCount: descriptor.itemCount,
            includesFolders: descriptor.includesFolders,
            intoFolderRow: intoFolderRow
        )
    }

    func cancel(jobID: UUID) {
        activeTasks[jobID]?.cancel()
        activeTasks[jobID] = nil
    }

    @discardableResult
    func transfer(
        from source: any RemoteTransferSource,
        to receiver: any RemoteTransferReceiver,
        intoFolderRow: Int?,
        statusHandler: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard canTransfer(from: source, to: receiver, intoFolderRow: intoFolderRow) else { return false }
        let jobID = UUID()
        let sourceName = source.transferProviderName
        let destName = receiver.transferProviderName

        // Clear stale notices on both panes so an older transfer's message never masquerades as the current one.
        source.clearTransferNotice()
        receiver.clearTransferNotice()

        let receiverBrowser = receiver.transferHostBrowser
        let sourceBrowser = source.transferHostBrowser
        let mirrorHost = receiverBrowser ?? sourceBrowser

        let publishProgress: @MainActor (String) -> Void = { [weak self, weak mirrorHost] message in
            statusHandler(message)
            mirrorHost?.showStatusContext(
                message,
                action: .init(title: "Stop", description: "Stop transfer") { self?.cancel(jobID: jobID) },
                progress: nil,
                isTransfer: true
            )
        }

        let publishTerminal: @MainActor (String) -> Void = { [weak mirrorHost, weak sourceBrowser] message in
            statusHandler(message)
            mirrorHost?.showStatusContext("", isTransfer: false)
            mirrorHost?.status.stringValue = message
            if let active = mirrorHost?.workspace?.activeBrowser, active !== mirrorHost {
                active.status.stringValue = message
            } else if let sourceBrowser, sourceBrowser !== mirrorHost {
                sourceBrowser.status.stringValue = message
            }
        }

        publishProgress("Preparing transfer from \(sourceName) to \(destName)…")

        let task = Task { @MainActor [weak self] in
            defer { self?.activeTasks[jobID] = nil }
            do {
                let stagedURLs = try await source.exportSelectedItems(into: jobID) { message in
                    publishProgress(message)
                }
                try Task.checkCancellation()
                guard !stagedURLs.isEmpty else {
                    await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                    publishTerminal("Nothing to transfer from \(sourceName).")
                    return
                }
                publishProgress("Uploading \(stagedURLs.count) item(s) to \(destName)…")
                let accepted = receiver.acceptStagedTransfer(urls: stagedURLs, intoFolderRow: intoFolderRow) {
                    Task { await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID) }
                }
                if accepted {
                    // Hand off status ownership to the receiver's native upload task.
                    mirrorHost?.showStatusContext("", isTransfer: false)
                } else {
                    await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                    publishTerminal("\(destName) is busy or unavailable for this transfer right now.")
                }
            } catch is CancellationError {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                publishTerminal("Cancelled transfer from \(sourceName) to \(destName).")
            } catch {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                publishTerminal(Self.userMessage(for: error, sourceName: sourceName, destName: destName))
            }
        }
        activeTasks[jobID] = task
        return true
    }

    static func userMessage(for error: Error, sourceName: String, destName: String) -> String {
        if let f = error as? GoogleDriveFailure { return f.userMessage }
        if let f = error as? OneDriveFailure { return f.userMessage }
        if let f = error as? DropboxFailure { return f.userMessage }
        if let f = error as? PCloudRESTFailure { return f.userMessage }
        if let f = error as? WebDAVFailure { return f.userMessage }
        if let f = error as? S3Failure { return f.userMessage }
        if let f = error as? SeafileFailure { return f.userMessage }
        if let f = error as? KDriveRESTFailure { return f.userMessage }
        if let f = error as? KoofrRESTFailure { return f.userMessage }
        if let f = error as? FileOperationFailure { return f.localizedDescription }
        let desc = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !desc.isEmpty {
            return "Transfer from \(sourceName) to \(destName) failed: \(desc)"
        }
        return "Could not transfer from \(sourceName) to \(destName)."
    }
}
