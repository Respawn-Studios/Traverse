import Foundation

/// Resolves concise hover descriptions for technical status bar terms
/// (such as "Partial listing", "Read-only", or "Online only") without
/// cluttering the status bar or altering plain folder item counts.
public enum StatusTooltipCatalog {
    private static let entries: [(needle: String, explanation: String)] = [
        ("partial listing", "Partial listing: Only the currently loaded page or readable subset is shown due to server pagination, a listing limit, or an interrupted read. Use Next Page or Refresh to load more."),
        ("partial search", "Partial search: Results stopped at a page, folder, or time limit. Matching items outside the checked scope may not appear."),
        ("incomplete listing", "Incomplete listing: Some items could not be read due to permissions or I/O errors. Items already loaded remain visible."),
        ("observed so far", "Observed so far: Streaming directory read is still in progress; item counts update as the server responds."),
        ("mounted read-only", "Mounted read-only: This volume is mounted without write access. You can browse and copy files out, but modifications are disabled."),
        ("read-only", "Read-only: You can browse, preview, and copy items out, but creating, renaming, editing, or deleting is disabled here."),
        ("read only", "Read-only: You can browse, preview, and copy items out, but creating, renaming, editing, or deleting is disabled here."),
        ("online-only files hidden", "Online-only files hidden: Cloud placeholders not downloaded to this Mac are hidden from this view."),
        ("online only", "Online only: Stored in cloud storage and not currently downloaded to this Mac."),
        ("more items available", "More items available: Additional pages exist on the server. Choose Next Page to fetch the next batch."),
        ("some item details unavailable", "Some item details unavailable: Size, dates, or permissions could not be read for one or more items."),
        ("access details unavailable", "Access details unavailable: macOS did not report read/write permissions for this location."),
        ("linked navigation", "Linked navigation: Both split panes follow matching subfolder names when you navigate."),
        ("no per-file checksums", "No per-file checksums: TAR archives verify stream readability rather than individual file CRCs."),
        ("content locked", "Content locked: The cloud provider marked this file read-only or locked against edits."),
        ("activity needs review", "Activity needs review: Recent remote changes could not be verified automatically. Open Activity to review."),
        ("listing needs refresh", "Listing needs refresh: Remote contents may have changed since this page was loaded. Press Command-R to refresh."),
        ("checking checkout", "Checking checkout: Reading Git repository status and branch state in the background.")
    ]

    /// Returns a rich hover description for `statusText`, preserving distinct explicit tooltips
    /// (such as multi-line search summaries or attention notices) and returning `nil` for plain
    /// status strings (such as "12 items") with no explicit tooltip.
    public static func tooltip(for statusText: String, explicit: String? = nil) -> String? {
        let trimmedExplicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStatus = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedExplicit, !trimmedExplicit.isEmpty, trimmedExplicit != trimmedStatus {
            return trimmedExplicit
        }
        guard !trimmedStatus.isEmpty else { return nil }
        let lowered = trimmedStatus.lowercased()
        var matched: [String] = []
        var seenReadOnly = false
        var seenOnlineOnly = false
        for entry in entries {
            guard lowered.contains(entry.needle) else { continue }
            if entry.needle == "mounted read-only" || entry.needle == "read-only" || entry.needle == "read only" {
                if seenReadOnly { continue }
                seenReadOnly = true
            }
            if entry.needle == "online-only files hidden" || entry.needle == "online only" {
                if seenOnlineOnly { continue }
                seenOnlineOnly = true
            }
            matched.append(entry.explanation)
        }
        guard !matched.isEmpty else {
            return trimmedExplicit?.isEmpty == false ? trimmedExplicit : nil
        }
        return ([trimmedStatus] + matched).joined(separator: "\n\n")
    }
}
