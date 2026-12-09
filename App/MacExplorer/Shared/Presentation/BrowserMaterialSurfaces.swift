import AppKit
import ExplorerCore

@MainActor
extension BrowserViewController {
    func updateMaterialSurfaces() {
        workspace?.updateChromeBackdrop()
        // One continuous workspace backdrop connects adjoining chrome regions.
        // Standalone windows retain their independent native backdrop.
        for surface in [navigationSurface, sidebarSurface, statusSurface, contentSurface, addressLayout?.bottomSurface] {
            surface?.usesWindowBackdrop = workspace == nil
        }

        let theme = settings.theme
        let appAppearance = settings.appearance
        InterfaceAccent.themeAccentOverride = theme.globalAccent
        let titleStyle = BrowserThemeResolver.resolve(section: .titleAndTabs, configuration: theme, appAppearance: appAppearance)
        let navStyle = BrowserThemeResolver.resolve(section: .navigationBar, configuration: theme, appAppearance: appAppearance)
        let sidebarStyle = BrowserThemeResolver.resolve(section: .sidebar, configuration: theme, appAppearance: appAppearance)
        let statusStyle = BrowserThemeResolver.resolve(section: .statusBar, configuration: theme, appAppearance: appAppearance)
        let contentStyle = BrowserThemeResolver.resolve(section: .fileContent, configuration: theme, appAppearance: appAppearance)

        view.window?.titlebarAppearsTransparent = titleStyle.isGlass
        view.window?.backgroundColor = contentStyle.opaqueColor
        (view.window as? BrowserWindow)?.titlebarMaterial?.surface.applyThemeStyle(titleStyle)
        addressLayout?.bottomSurface.applyThemeStyle(navStyle)
        navigationSurface?.applyThemeStyle(navStyle)
        tabStrip.isGlassEnabled = titleStyle.isGlass
        tabStrip.themeStyle = titleStyle
        if let addressSurface = pathField.superview as? AddressSurfaceView {
            addressSurface.isGlassEnabled = navStyle.isGlass
            addressSurface.themeStyle = navStyle
        }
        filterField.isGlassEnabled = navStyle.isGlass
        filterField.themeStyle = navStyle
        metadataSearch.queryField.isGlassEnabled = navStyle.isGlass
        metadataSearch.queryField.themeStyle = navStyle
        tabStrip.drawsSolidBackground = false
        pathContainer.drawsSolidBackground = false

        // Sidebar: respect explicit Theme Studio per-section override first;
        // otherwise bridge Sidebar Customization background preferences cleanly.
        let customization = sidebarCustomization.preferences
        let ws = NSWorkspace.shared
        let allowGlass = !ws.accessibilityDisplayShouldReduceTransparency && !ws.accessibilityDisplayShouldIncreaseContrast
        if theme.hasOverride(for: .sidebar) || customization.backgroundStyle == .glass {
            sidebarSurface?.applyThemeStyle(sidebarStyle)
            sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            switch customization.backgroundStyle {
            case .glass:
                sidebarSurface?.applyThemeStyle(sidebarStyle)
                sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
            case .vibrant:
                var vibrantTheme = theme.effectiveTheme(for: .sidebar)
                vibrantTheme.material = .liquidGlass
                var tempConfig = theme
                tempConfig.sectionOverrides[.sidebar] = vibrantTheme
                sidebarSurface?.applyThemeStyle(BrowserThemeResolver.resolve(section: .sidebar, configuration: tempConfig, appAppearance: appAppearance))
                sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
            case .solid:
                var solidTheme = theme.effectiveTheme(for: .sidebar)
                solidTheme.material = .solid
                solidTheme.transparency = 0
                var tempConfig = theme
                tempConfig.sectionOverrides[.sidebar] = solidTheme
                sidebarSurface?.applyThemeStyle(BrowserThemeResolver.resolve(section: .sidebar, configuration: tempConfig, appAppearance: appAppearance))
                sidebarTintView?.layer?.backgroundColor = NSColor.clear.cgColor
            case .tinted:
                sidebarSurface?.applyThemeStyle(sidebarStyle)
                let opacity = allowGlass ? customization.tintOpacity : min(0.18, customization.tintOpacity)
                sidebarTintView?.layer?.backgroundColor = customization.tintColor.nsColor.withAlphaComponent(opacity).cgColor
            }
        }
        outline.selectionStyle = customization.selectionStyle

        statusSurface?.applyThemeStyle(statusStyle)
        contentSurface?.applyThemeStyle(contentStyle)

        let contentIsGlass = contentStyle.isGlass
        let contentSolidColor = contentStyle.opaqueColor
        (detailsHeader as? FileTableHeaderView)?.applyThemeStyle(contentStyle)
        (table.headerView as? FileTableHeaderView)?.applyThemeStyle(contentStyle)
        tableCornerView.applyThemeStyle(contentStyle)
        tableHeaderLeadingFill.applyThemeStyle(contentStyle)
        tableHeaderLeadingFill.isHidden = table.headerView == nil || folderScroll.isHidden
        (detailsHeader as? FileTableHeaderView)?.motionEnabled = settings.motion.allows(.sortIndicators)
        (table.headerView as? FileTableHeaderView)?.motionEnabled = settings.motion.allows(.sortIndicators)

        updateCloudListingMaterial()
        for owner in smbTabs.values { owner.rows.configure(glass: contentIsGlass, motion: settings.motion.allows(.sortIndicators), mode: settings.motion.mode, themeStyle: contentStyle) }
        for owner in sftpTabs.values { owner.rows.configure(glass: contentIsGlass, motion: settings.motion.allows(.sortIndicators), mode: settings.motion.mode, themeStyle: contentStyle) }
        currentArchive?.render()

        folderScroll.backgroundColor = contentSolidColor
        folderScroll.drawsBackground = !contentIsGlass
        folderScroll.contentView.drawsBackground = !contentIsGlass
        table.backgroundColor = contentIsGlass ? .clear : contentSolidColor
        iconBrowser.solidBackgroundColor = contentSolidColor
        iconBrowser.contentBackgroundIsTransparent = contentIsGlass
        volumeBrowser.solidBackgroundColor = contentSolidColor
        volumeBrowser.contentBackgroundIsTransparent = contentIsGlass
        view.needsDisplay = true
    }

    func updateCloudListingMaterial() {
        let drive = currentGoogleDriveTab
        guard let table = drive?.table ?? currentCloudListing?.table, let scroll = table.enclosingScrollView else { return }
        let contentStyle = BrowserThemeResolver.resolve(section: .fileContent, configuration: settings.theme, appAppearance: settings.appearance)
        let glass = contentStyle.isGlass
        let solidColor = contentStyle.opaqueColor
        if let header = table.headerView as? FileTableHeaderView {
            header.applyThemeStyle(contentStyle)
            header.motionEnabled = settings.motion.allows(.sortIndicators)
            header.motionMode = settings.motion.mode
        }
        if let corner = table.cornerView as? ThemedTableCornerView {
            corner.applyThemeStyle(contentStyle)
        } else {
            let corner = ThemedTableCornerView()
            corner.applyThemeStyle(contentStyle)
            table.cornerView = corner
        }
        table.usesAlternatingRowBackgroundColors = !glass && drive != nil && settings.theme.effectiveTheme(for: .fileContent).toneColor == nil
        table.backgroundColor = glass ? .clear : solidColor
        scroll.backgroundColor = solidColor
        scroll.drawsBackground = !glass
        scroll.contentView.drawsBackground = !glass
    }
}
