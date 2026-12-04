import AppKit
@_spi(Qualification) import NetworkStorage
import ExplorerCore
@_spi(Qualification) import LocalStorage

struct ConnectionReconnectIntent {
    let tab: UUID, visit: UUID
    let bookmark: WorkspaceConnectionBookmark
}

enum ConnectionStorageSpaceDisplay {
    case checking
    case reported(available: UInt64, total: UInt64, measuredAt: Date, readOnly: Bool)
    case unavailable
}

@MainActor extension BrowserViewController {
    func updateConnectionStatusIndicator() {
        guard isViewLoaded, !isBrowserSuspended else { return }
        if isGoogleDriveLocation {
            updateGoogleDriveConnectionStatus()
            return
        }
        if isWebDAVLocation {
            renderWebDAVStatus()
            return
        }
        if isDropboxLocation {
            renderDropboxStatus()
            return
        }
        if isOneDriveLocation {
            renderOneDriveStatus()
            return
        }
        if isSeafileLocation {
            renderSeafileStatus()
            return
        }
        if isS3BucketLocation {
            renderS3BucketStatus()
            return
        }
        if isKDriveAPILocation {
            renderKDriveStatus()
            return
        }
        if isPCloudAPILocation {
            renderPCloudStatus()
            return
        }
        if isKoofrAPILocation {
            renderKoofrStatus()
            return
        }
        connectionIndicator.contextAction = nil
        guard isRemoteLocation else {
            connectionIndicator.configure(nil, detail: "", motion: settings.motion)
            updateLocalStatusContext()
            return
        }
        let bookmark = tabs[activeIndex].connectionBookmark
        let progress = bookmark.flatMap { savedServerLocations.connectingPhase(for: $0) }
        let phase: ConnectionIndicatorPhase
        let protocolName: String
        if isSFTPLocation {
            protocolName = "SFTP"
            if progress != nil || sftpTabs[activeID]?.isClosing == true { phase = .connecting }
            else if let owner = sftpTabs[activeID] {
                phase = owner.session.latest.failure == .storage ? .attention
                    : owner.session.latest.failure == nil ? .connected : .disconnected
            } else { phase = .disconnected }
        } else {
            protocolName = "SMB"
            if progress != nil || smbTabs[activeID]?.isClosing == true { phase = .connecting }
            else if let owner = smbTabs[activeID] {
                let failure = owner.session.latest.failure
                phase = failure == .storage ? .attention : failure == nil || failure == .stopped ? .connected : .disconnected
            } else { phase = .disconnected }
        }
        var context = [protocolName, progress ?? phase.title]
        var lines = [context.joined(separator: " · ")]
        if let owner = sftpTabs[activeID] {
            let update = owner.session.latest
            lines.append(owner.savedConnection?.title ?? owner.root.displayHint)
            lines.append("Folder: " + owner.currentBrowserLocation.displayName)
            lines.append("Security: SSH encrypted")
            let access = owner.session.allowsFreshUploads ? "Read and write" : "Read only"
            lines.append("Access: " + access)
            if phase == .connected {
                appendStorageSpace(owner.storageSpaceDisplay, scope: "folder", context: &context, lines: &lines)
                context.append(access)
                if update.lastDirectoryResponseAt != nil, let elapsed = observedListingTime(update.lastDirectoryReadMilliseconds) {
                    context.append("Last read " + elapsed)
                }
            }
            if let count = update.snapshot?.count { lines.append("Items: " + count.formatted()) }
            lines += directoryTimingDetails(update.lastDirectoryReadMilliseconds,
                at: update.lastDirectoryResponseAt, title: "Latest directory read")
            lines.append("Connected: " + connectionObservationDate(owner.connectedAt))
            if owner.session.allowsInPlaceEditing { lines.append("Text editing with checked Save") }
            if owner.remoteActions != nil { lines.append("Rename and permanent Delete available") }
        } else if let owner = smbTabs[activeID] {
            lines.append(owner.savedConnection?.title ?? owner.root.displayHint)
            lines.append("Folder: " + owner.currentBrowserLocation.displayName)
            let update = owner.session.latest
            lines.append("Security: " + (update.security == .encrypted ? "SMB 3.1.1 encrypted" : update.security == .signed ? "SMB 3.1.1 signed" : "Not established"))
            let access = owner.uploads != nil ? "Read and write" : "Read only"
            lines.append("Access: " + access)
            if phase == .connected {
                appendStorageSpace(owner.storageSpaceDisplay, scope: "share", context: &context, lines: &lines)
                context.append(access)
                if owner.lastDirectoryListingAt != nil, let elapsed = observedListingTime(owner.lastDirectoryListingMilliseconds) {
                    context.append("Last listing " + elapsed)
                }
            }
            if let count = update.snapshot?.count { lines.append("Items: " + count.formatted()) }
            lines += directoryTimingDetails(owner.lastDirectoryListingMilliseconds,
                at: owner.lastDirectoryListingAt, title: "Latest complete listing")
            lines.append("Connected: " + connectionObservationDate(owner.connectedAt))
        } else if let bookmark { lines.append(bookmark.title) }
        if phase == .disconnected {
            lines.append(bookmark == nil ? "Click to sign in to this server." : "Click to reconnect using saved sign-in details.")
            lines.append("Interrupted transfers are kept for review.")
        } else if phase == .attention {
            lines.append("Status: " + status.stringValue)
        }
        connectionIndicator.configure(phase, detail: String(lines.joined(separator: "\n").prefix(2048)), motion: settings.motion)
        showStatusContext(context.joined(separator: " · "), action: remoteFooterAction(for: phase, protocolName: protocolName))
    }

    private func appendStorageSpace(_ display: ConnectionStorageSpaceDisplay?, scope: String,
                                    context: inout [String], lines: inout [String]) {
        switch display {
        case .checking:
            context.append("Checking server space…")
        case .reported(let availableBytes, let totalBytes, let measuredAt, let readOnly):
            let available = FileSizeText.unsigned(availableBytes)
            let capacity = FileSizeText.unsigned(totalBytes)
            context.append(available + " available")
            lines.append("Server-reported \(scope) space: \(available) available of \(capacity)")
            if readOnly { lines.append("Filesystem reports read-only access.") }
            lines.append("Measured at " + connectionObservationDate(measuredAt, time: .standard))
        case .unavailable:
            context.append("Space unavailable")
            lines.append("The server didn’t report usable space for this \(scope).")
        case nil:
            break
        }
    }

    private var remoteFooterReview: RemoteUploadHistoryAction? {
        if isSFTPLocation {
            if let owner = sftpTabs[activeID] {
                guard owner.operationNotice?.needsAttention == true, owner.operationNotice?.showsUploadHistory == true else { return nil }
                return owner.showUploadHistory
            }
            return sftpClosedUploadNotices[activeID]?.showHistory
        }
        if let owner = smbTabs[activeID] {
            guard owner.operationNotice?.needsAttention == true, owner.operationNotice?.showsUploadHistory == true else { return nil }
            return owner.showUploadHistory
        }
        return smbClosedUploadNotices[activeID]?.showHistory
    }

    private func remoteFooterAction(for phase: ConnectionIndicatorPhase, protocolName: String) -> StatusContextAction? {
        guard phase != .connecting else { return nil }
        if remoteFooterReview != nil {
            return currentStatusAction(title: "Review…", description: "Review \(protocolName) transfer activity") { browser in
                browser.remoteFooterReview?(browser.settings, browser.viewIfLoaded?.window)
            }
        }
        if phase == .disconnected, commandEnabled(#selector(BrowserViewController.reconnectFromConnectionStatus(_:))) {
            return currentStatusAction(title: "Reconnect…", description: "Reconnect this \(protocolName) tab") { browser in
                guard browser.commandEnabled(#selector(BrowserViewController.reconnectFromConnectionStatus(_:))) else { return }
                browser.reconnectFromConnectionStatus(nil)
            }
        }
        if phase == .connected, let owner = sftpTabs[activeID], owner.canCheckStorageSpace {
            return currentStatusAction(title: "Check Space", description: "Check server-reported space for this folder") { [weak owner] browser in
                guard let owner, browser.sftpTabs[browser.activeID] === owner else { return }
                owner.checkStorageSpace()
            }
        }
        if phase == .connected, let owner = smbTabs[activeID], owner.canCheckStorageSpace {
            return currentStatusAction(title: "Check Space", description: "Check server-reported space for this SMB share") { [weak owner] browser in
                guard let owner, browser.smbTabs[browser.activeID] === owner else { return }
                owner.checkStorageSpace()
            }
        }
        guard commandEnabled(#selector(BrowserViewController.showCurrentConnectionProperties(_:))) else { return nil }
        return currentStatusAction(title: "Details…", description: "Show \(protocolName) connection properties") { browser in
            guard browser.commandEnabled(#selector(BrowserViewController.showCurrentConnectionProperties(_:))) else { return }
            browser.showCurrentConnectionProperties(nil)
        }
    }

    private func observedListingTime(_ milliseconds: Double?) -> String? {
        guard let milliseconds, milliseconds.isFinite, milliseconds >= 0 else { return nil }
        let value = milliseconds < 1 ? "<1" : milliseconds.formatted(.number.precision(.fractionLength(0)))
        return value + " ms"
    }

    private func directoryTimingDetails(_ milliseconds: Double?, at date: Date?, title: String) -> [String] {
        guard let value = observedListingTime(milliseconds), let date else { return [] }
        return ["\(title): \(value)", "Includes server response and local processing.",
            "Measured at " + connectionObservationDate(date, time: .standard)]
    }

    private func connectionObservationDate(_ date: Date, time: Date.FormatStyle.TimeStyle = .shortened) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: time)
    }

    @objc func reconnectFromConnectionStatus(_ sender: Any?) {
        guard !isBrowserSuspended, isActiveCommandPane, isRemoteLocation,
              view.window?.attachedSheet == nil else { return }
        guard let bookmark = tabs[activeIndex].connectionBookmark else { showSMBConnections(sender); return }
        if let target = WorkspaceReconnectTarget(browser: self), target.isCurrent {
            _ = startSavedServerConnection(bookmark, reconnect: target, allowsFormFallback: false)
            updateConnectionStatusIndicator(); return
        }
        guard commandEnabled(#selector(disconnectCurrentConnection(_:))) else { return }
        reconnectAfterDisconnect = .init(tab: activeID, visit: sessionID, bookmark: bookmark)
        disconnectCurrentConnection(sender)
        updateConnectionStatusIndicator()
    }
    func completeConnectionReconnect(afterClosing tab: UUID) {
        guard let intent = reconnectAfterDisconnect, intent.tab == tab else { return }
        reconnectAfterDisconnect = nil
        guard activeID == intent.tab, sessionID == intent.visit,
              tabs[activeIndex].connectionBookmark == intent.bookmark,
              let target = WorkspaceReconnectTarget(browser: self), target.isCurrent else { return }
        _ = startSavedServerConnection(intent.bookmark, reconnect: target, allowsFormFallback: false)
    }
}
