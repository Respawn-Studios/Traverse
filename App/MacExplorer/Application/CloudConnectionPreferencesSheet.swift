import AppKit
import ExplorerCore

/// Native sheet for customizing confirmation and session-refresh behavior on a
/// single cloud connection without changing global defaults for other drives.
@MainActor
enum CloudConnectionPreferencesSheet {
    static func present(
        connectionKey: String,
        displayName: String,
        providerMark: BrowserProviderMark? = nil,
        settings: BrowserSettings,
        in window: NSWindow
    ) {
        let controller = SheetController(
            connectionKey: connectionKey,
            displayName: displayName,
            providerMark: providerMark,
            settings: settings
        )
        controller.present(in: window)
    }

    @MainActor
    private final class SheetController: NSObject {
        private let connectionKey: String
        private let displayName: String
        private let settings: BrowserSettings
        private let sheetWindow: NSWindow

        private let modeControl = NSSegmentedControl(labels: ["Use Global Defaults", "Custom for This Connection"], trackingMode: .selectOne, target: nil, action: nil)
        private let sensitiveButton = NSButton(title: "Apply Sensitive Drive Preset", target: nil, action: nil)
        private let confirmUploads = NSButton(checkboxWithTitle: "Ask before uploading or copying files here", target: nil, action: nil)
        private let confirmConflicts = NSButton(checkboxWithTitle: "Confirm before replacing conflicting files", target: nil, action: nil)
        private let confirmPermanentDelete = NSButton(checkboxWithTitle: "Confirm before permanently deleting items", target: nil, action: nil)
        private let confirmTrash = NSButton(checkboxWithTitle: "Always ask before moving items to Trash", target: nil, action: nil)
        private let autoRefresh = NSButton(checkboxWithTitle: "Automatically refresh sign-in in the background", target: nil, action: nil)

        private var selfRetention: SheetController?

        init(
            connectionKey: String,
            displayName: String,
            providerMark: BrowserProviderMark?,
            settings: BrowserSettings
        ) {
            self.connectionKey = connectionKey
            self.displayName = displayName
            self.settings = settings
            self.sheetWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            super.init()
            buildUI(providerMark: providerMark)
            loadCurrentState()
        }

        private func buildUI(providerMark: BrowserProviderMark?) {
            sheetWindow.title = "Connection Preferences"
            sheetWindow.isReleasedWhenClosed = false

            let root = NSView(frame: sheetWindow.contentRect(forFrameRect: sheetWindow.frame))
            root.translatesAutoresizingMaskIntoConstraints = false

            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 10
            header.translatesAutoresizingMaskIntoConstraints = false

            if let image = providerMark?.image(maximumSize: 28) {
                let iconView = NSImageView(image: image)
                iconView.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    iconView.widthAnchor.constraint(equalToConstant: 28),
                    iconView.heightAnchor.constraint(equalToConstant: 28),
                ])
                header.addArrangedSubview(iconView)
            }

            let titleStack = NSStackView()
            titleStack.orientation = .vertical
            titleStack.alignment = .leading
            titleStack.spacing = 2
            let titleLabel = NSTextField(labelWithString: displayName)
            titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
            let subtitleLabel = NSTextField(labelWithString: "Customize confirmation prompts and background refresh for this connection.")
            subtitleLabel.font = .systemFont(ofSize: 11)
            subtitleLabel.textColor = .secondaryLabelColor
            subtitleLabel.lineBreakMode = .byWordWrapping
            titleStack.addArrangedSubview(titleLabel)
            titleStack.addArrangedSubview(subtitleLabel)
            header.addArrangedSubview(titleStack)

            modeControl.target = self
            modeControl.action = #selector(modeChanged)
            modeControl.translatesAutoresizingMaskIntoConstraints = false

            sensitiveButton.bezelStyle = .rounded
            sensitiveButton.controlSize = .small
            sensitiveButton.target = self
            sensitiveButton.action = #selector(applySensitivePreset)

            let checks = NSStackView(views: [
                confirmUploads,
                confirmConflicts,
                confirmTrash,
                confirmPermanentDelete,
                autoRefresh,
                sensitiveButton,
            ])
            checks.orientation = .vertical
            checks.alignment = .leading
            checks.spacing = 8
            checks.translatesAutoresizingMaskIntoConstraints = false

            let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
            cancelButton.keyEquivalent = "\u{1b}"
            let saveButton = NSButton(title: "Save", target: self, action: #selector(saveAndClose))
            saveButton.keyEquivalent = "\r"
            saveButton.bezelStyle = .rounded

            let footer = NSStackView(views: [NSView(), cancelButton, saveButton])
            footer.orientation = .horizontal
            footer.spacing = 8
            footer.translatesAutoresizingMaskIntoConstraints = false

            let divider = NSBox()
            divider.boxType = .separator
            divider.translatesAutoresizingMaskIntoConstraints = false

            root.addSubview(header)
            root.addSubview(modeControl)
            root.addSubview(checks)
            root.addSubview(divider)
            root.addSubview(footer)
            sheetWindow.contentView = root

            NSLayoutConstraint.activate([
                root.widthAnchor.constraint(equalToConstant: 460),
                header.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
                header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

                modeControl.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
                modeControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                modeControl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

                checks.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 14),
                checks.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
                checks.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

                divider.topAnchor.constraint(equalTo: checks.bottomAnchor, constant: 16),
                divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

                footer.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 12),
                footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            ])
        }

        private func loadCurrentState() {
            let existing = settings.cloudPreferences.connectionOverrides[connectionKey]
            let usesCustom = existing?.usesCustomPolicy == true
            modeControl.selectedSegment = usesCustom ? 1 : 0
            let policy = usesCustom ? (existing?.policy ?? settings.cloudPreferences.globalDefaults) : settings.cloudPreferences.globalDefaults
            apply(policy: policy)
            syncControlEnabledState()
        }

        private func apply(policy: CloudConfirmationPolicy) {
            confirmUploads.state = policy.confirmAdditiveUploads ? .on : .off
            confirmConflicts.state = policy.confirmOverwritesAndConflicts ? .on : .off
            confirmPermanentDelete.state = policy.confirmPermanentDeletions ? .on : .off
            confirmTrash.state = (policy.confirmTrash ?? settings.asksBeforeMovingToTrash) ? .on : .off
            autoRefresh.state = policy.autoRefreshSessions ? .on : .off
        }

        private func syncControlEnabledState() {
            let custom = modeControl.selectedSegment == 1
            for control in [confirmUploads, confirmConflicts, confirmPermanentDelete, confirmTrash, autoRefresh, sensitiveButton] {
                control.isEnabled = custom
            }
            if !custom {
                apply(policy: settings.cloudPreferences.globalDefaults)
            }
        }

        @objc private func modeChanged() {
            syncControlEnabledState()
        }

        @objc private func applySensitivePreset() {
            modeControl.selectedSegment = 1
            apply(policy: .sensitiveConnection)
            syncControlEnabledState()
        }

        @objc private func cancel() {
            sheetWindow.sheetParent?.endSheet(sheetWindow, returnCode: .cancel)
        }

        @objc private func saveAndClose() {
            let usesCustom = modeControl.selectedSegment == 1
            let policy = CloudConfirmationPolicy(
                confirmAdditiveUploads: confirmUploads.state == .on,
                confirmOverwritesAndConflicts: confirmConflicts.state == .on,
                confirmPermanentDeletions: confirmPermanentDelete.state == .on,
                confirmTrash: confirmTrash.state == .on,
                autoRefreshSessions: autoRefresh.state == .on
            )
            settings.cloudPreferences.setOverride(
                CloudConnectionPreferenceOverride(
                    connectionKey: connectionKey,
                    displayName: displayName,
                    usesCustomPolicy: usesCustom,
                    policy: policy
                )
            )
            sheetWindow.sheetParent?.endSheet(sheetWindow, returnCode: .OK)
        }

        func present(in window: NSWindow) {
            selfRetention = self
            window.beginSheet(sheetWindow) { [weak self] _ in
                self?.selfRetention = nil
            }
        }
    }
}
