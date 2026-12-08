import AppKit

@MainActor
extension BrowserViewController {
    func updateMaterialSurfaces() {
        workspace?.updateChromeBackdrop()
        // One continuous workspace backdrop connects adjoining chrome regions.
        // Standalone windows retain their independent native backdrop.
        for surface in [navigationSurface, sidebarSurface, statusSurface, contentSurface, addressLayout?.bottomSurface] {
            surface?.usesWindowBackdrop = workspace == nil
        }
        let workspace = NSWorkspace.shared
        func enabled(_ region: Bool) -> Bool {
            BrowserMaterialPolicy.glassEnabled(style: settings.navigationStyle, enabled: region,
                reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
        }
        let navigation = enabled(settings.glassNavigation)
        view.window?.titlebarAppearsTransparent = navigation
        (view.window as? BrowserWindow)?.titlebarMaterial?.surface.isGlassEnabled = navigation
        addressLayout?.bottomSurface.isGlassEnabled = navigation
        navigationSurface?.isGlassEnabled = navigation
        tabStrip.isGlassEnabled = navigation
        (pathField.superview as? AddressSurfaceView)?.isGlassEnabled = navigation
        filterField.isGlassEnabled = navigation
        metadataSearch.queryField.isGlassEnabled = navigation
        tabStrip.drawsSolidBackground = false
        pathContainer.drawsSolidBackground = false
        let customization = sidebarCustomization.preferences
        let allowGlass = !workspace.accessibilityDisplayShouldReduceTransparency
            && !workspace.accessibilityDisplayShouldIncreaseContrast
        switch customization.backgroundStyle {
        case .glass:
            sidebarSurface?.isGlassEnabled = enabled(settings.glassSidebar)
            sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
        case .vibrant:
            sidebarSurface?.isGlassEnabled = allowGlass
            sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
        case .solid:
            sidebarSurface?.isGlassEnabled = false
            sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
        case .tinted:
            sidebarSurface?.isGlassEnabled = allowGlass && settings.glassSidebar
            let opacity = allowGlass ? customization.tintOpacity : min(0.18, customization.tintOpacity)
            sidebarTintView?.layer?.backgroundColor = customization.tintColor.nsColor.withAlphaComponent(opacity).cgColor
        }
        outline.selectionStyle = customization.selectionStyle
        statusSurface?.isGlassEnabled = enabled(settings.glassStatusBar)
        let content = enabled(settings.glassFileContent)
        (detailsHeader as? FileTableHeaderView)?.usesGlass = content
        (table.headerView as? FileTableHeaderView)?.usesGlass = content
        (detailsHeader as? FileTableHeaderView)?.motionEnabled = settings.motion.allows(.sortIndicators)
        (table.headerView as? FileTableHeaderView)?.motionEnabled = settings.motion.allows(.sortIndicators)
        contentSurface?.isGlassEnabled = content
        updateCloudListingMaterial()
        for owner in smbTabs.values { owner.rows.configure(glass: content, motion: settings.motion.allows(.sortIndicators), mode: settings.motion.mode) }
        for owner in sftpTabs.values { owner.rows.configure(glass: content, motion: settings.motion.allows(.sortIndicators), mode: settings.motion.mode) }
        folderScroll.backgroundColor = .controlBackgroundColor
        folderScroll.drawsBackground = !content
        folderScroll.contentView.drawsBackground = !content
        table.backgroundColor = content ? .clear : .controlBackgroundColor
        iconBrowser.contentBackgroundIsTransparent = content
        volumeBrowser.contentBackgroundIsTransparent = content
        view.needsDisplay = true
    }

    func updateCloudListingMaterial() {
        let drive = currentGoogleDriveTab
        guard let table = drive?.table ?? currentCloudListing?.table, let scroll = table.enclosingScrollView else { return }
        let glass = contentSurface?.isGlassEnabled == true
        if let header = table.headerView as? FileTableHeaderView {
            header.usesGlass = glass
            header.motionEnabled = settings.motion.allows(.sortIndicators)
            header.motionMode = settings.motion.mode
        }
        table.usesAlternatingRowBackgroundColors = !glass && drive != nil
        table.backgroundColor = glass ? .clear : .controlBackgroundColor
        scroll.backgroundColor = .controlBackgroundColor
        scroll.drawsBackground = !glass
        scroll.contentView.drawsBackground = !glass
    }
}
