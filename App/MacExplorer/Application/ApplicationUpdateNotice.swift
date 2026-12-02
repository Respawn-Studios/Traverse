import AppKit

/// Acknowledge an update once the browser is idle. Release notes open on request.
@MainActor final class ApplicationUpdateNotice {
    static let shared = ApplicationUpdateNotice()
    private var presentation: IdleBrowserPresentation?

    func configure(browser: BrowserViewController) {
        let edition = AppFeatureAvailability.policy.edition
        guard edition == .preview || edition == .directPublic || edition == .publicRelease || edition == .appStore,
              let build = UInt64(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""), build > 0
        else { return }
        let confirmed = ApplicationUpdates.shared.confirmedInstalledBuild == build
        if !browser.settings.updateNotices.shouldPresent(build: build, confirmedInstallation: confirmed) {
            browser.settings.updateNotices.record(build: build)
            return
        }
        presentation = IdleBrowserPresentation(browser: browser) { [weak self] browser in
            guard ApplicationCrashReports.shared.allowsOptionalStartupMessage,
                  let window = browser.viewIfLoaded?.window else { return }
            let settings = browser.settings
            guard settings.updateNotices.shouldPresent(build: build, confirmedInstallation: confirmed) else {
                settings.updateNotices.record(build: build)
                self?.presentation = nil
                return
            }
            let alert = NSAlert()
            alert.messageText = "Traverse has been updated successfully"
            alert.informativeText = """
                Thank you for using Traverse so far!

                If you enjoy using Traverse, you can support the project on Buy Me a Coffee. Starring the GitHub repository or sharing it helps others discover Traverse.
                """
            alert.accessoryView = self?.supportActions()
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "What’s New…")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t show after future updates"
            settings.updateNotices.record(build: build)
            self?.presentation = nil
            alert.beginSheetModal(for: window) { [weak browser] response in
                if alert.suppressionButton?.state == .on { settings.updateNotices.enabled = false }
                if response == .alertSecondButtonReturn, let browser, !browser.isBrowserSuspended {
                    TraverseHelpController.shared.show(.whatsNew, from: browser)
                }
            }
        }
    }

    func reconsider() { presentation?.consider() }

    private func supportActions() -> NSView {
        let support = NSButton(title: "Buy Me a Coffee", target: self, action: #selector(openFunding))
        let source = NSButton(title: "Traverse on GitHub", target: self, action: #selector(openSource))
        for button in [support, source] { button.bezelStyle = .inline }
        let actions = NSStackView(views: [support, source])
        actions.spacing = 8
        actions.setFrameSize(actions.fittingSize)
        return actions
    }

    @objc private func openFunding() {
        if let url = CommunitySupportLinks.funding { NSWorkspace.shared.open(url) }
    }

    @objc private func openSource() {
        if let url = CommunitySupportLinks.source { NSWorkspace.shared.open(url) }
    }
}
