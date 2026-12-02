# Traverse 0.5.0 guide

This guide covers the public direct edition, build 134, for Apple Silicon and
Intel Macs running macOS 15 or later. For the installer that matches your Mac
and its release notes, see [GitHub Releases](https://github.com/Respawn-Studios/Traverse/releases).

## Start in This Mac

**This Mac** shows mounted volumes above **Network Storage**. Use **+** next to
Network Storage to add a connection. You can also choose **Go → Connections →
Add Network Connection…**. The catalog groups connection types and lets you
search by name or protocol. Select a result to open its setup. Use **Back** to
return to the catalog without losing your search.

- Choose **Use Server Address…** to start an SMB or SFTP connection from an
  address. For SMB, you can enter the server first and supply the share in setup.
- Choose **Find Nearby Servers** to look for advertised SMB and SFTP services.
  If macOS asks for Local Network permission, you can allow discovery or keep
  using a server address directly.
- Give frequently used servers a name and remember the connection. Open it
  from the sidebar or This Mac. Saved sign-in details, when offered, use
  macOS Keychain. Missing credentials or a changed SSH host identity can
  still require your attention.

See [server setup, reconnect and transfers](features.md#sftp-and-smb).

## Open cloud storage already on your Mac

| Storage | Choose in Network Storage |
| --- | --- |
| iCloud Drive | **iCloud Drive → Open Drive** for the session shortcut. If Traverse cannot open the usual location with its current access, choose the folder. |
| Google Drive for desktop | **Google Drive for desktop**. For a mirrored directory, use **Google Drive Mirror** and choose the local My Drive directory configured in Google's app. |
| OneDrive, Dropbox or Box | **OneDrive on this Mac**, **Dropbox on this Mac** or **Box Drive**, then choose the provider's top-level folder. |
| Proton Drive or another sync app | Choose its synced-folder entry if available, or **Custom Synced Folder** and select the folder. |

Select **Remember folder access** in the folder picker to retain a named entry in
**Locations** and **This Mac → Network Storage**. Right-click it to rename
the shortcut, open a new tab or remove the shortcut. Removing it leaves the
provider files in place. Use **Settings → Permissions** to remove access
you remembered. If the Traverse picker can't reach a location, **Use System
Picker…** lets macOS handle the folder choice.

Right-click **Locations** and choose **Open Cloud Folder…** when you want a
specific synced subfolder. In a named drive tab, choose **Hide Online-Only
Files** in the filter menu to focus on available files. macOS or the sync app
controls availability. For a placeholder that cannot be previewed, use the
provider's download or offline command, then return to Traverse.

In a named iCloud Drive tab, select an available text file and use **Preview**
to read it. If **Edit a Local Copy…** is offered, choose a local folder for the
draft. Saving the draft updates that local copy. Other named sync drives can
preview eligible available text, images and PDFs.

Direct provider account sign-in and direct API writes are part of separately
configured Preview or Development builds. The public package uses installed
sync providers, iCloud Drive through macOS, and the supported SMB/SFTP
connections. Provider-native actions such as cloud revision lists,
cross-account copies and original cloud saves depend on provider, build and
permissions. See [cloud connection details](features.md#cloud-provider-connections).

## Arrange and search a workspace

Use tabs and up to four panes to keep a source and destination in view.
Drag the sidebar divider left to collapse it or drag it back to reveal the
sidebar. This Mac cards reflow as available width changes, including split
panes. Choose appearance and motion in Settings. System Reduce Motion takes
priority.

The toolbar search keeps the query separate from the scope. Use **Filter
Loaded Items** for the current listing, **Search Folder** for local filename
or metadata search, and **Search This Mac** for available indexed locations.
Server **Find** uses the current server directory. See the [workspace
reference](features.md#workspace-and-navigation) and [search reference](features.md#search-and-private-names).

## Compare a local Git branch

1. Open the checkout in a local browser pane and open the Git controls in the footer.
2. Choose **Compare With Local Branch…**. Type a branch name to filter the
   chooser. Choose **Compare Branch** to open the review, or press **Escape**
   to return to the browser.
3. Use **Check Contents** in the comparison when you need to verify whether
   the file data matches. Open a row to review an eligible text diff.

This comparison leaves the current checkout in place. Use **Switch Checkout…**
when you intend to change branches. The separate checkout review checks for
work that could be affected. Open the Git controls to refresh the index summary.
To keep the staged count in view, enable **Show Git index counts in the
footer** in Settings. See the [Git reference](features.md#git-inside-a-folder).

## Create, preview and search more files

**New File…** accepts a full filename, such as `settings.toml` or `notes`.
An empty file with no extension starts as plain text. With distinctive
content, Traverse can infer a suitable mode for extensionless source,
configuration, data and subtitle documents. Examples include source with a
recognizable shebang, a structured configuration, and an SRT caption file.

Use the editor's syntax language picker to choose a different mode. When the
editor recognizes a type and you save a new copy, the proposed extension is
editable. Saving changes to the original leaves its existing name in place.

Use **Preview** to inspect recognized extensionless documents, images,
archives or media. Traverse checks their headers and uses the available
viewer. Recognition depends on the format and available file bytes, and the
filename remains unchanged. In an editor, the document preview moves below the
text when the window is too narrow for readable side-by-side columns.

For an open local project, choose **Edit → Search Scope → Find in Project…**.
Pick a language or text family to narrow results, or use the full supported
text list. A relative path in **Folder** narrows the search to a subtree. Use
**Stop** to interrupt a batch and **Search More** to continue when the dialog
offers it. Open a match with Return. Use **Find in Open Editors** for draft
text that has yet to be saved.

The **Edit → Selection** submenu groups commands that change or extend a
selection. **Edit → JSON** appears when the current document supports its JSON
tools. Use the [editor reference](features.md#text-editor) for format-specific
checks, structure navigation, saved versions and keyboard commands.

## Recover from an interrupted operation

Open **Review** in the footer to see **Operation Recovery**. **Needs
Attention** shows current reminders, **Undo** shows eligible reversals, and
**History** retains past operation records.

1. Read the result before retrying a stopped, partial or uncertain operation.
   Keep its source and any retained copies available until you confirm where
   the intended output ended up.
2. In **Needs Attention**, select the reminders you have reviewed and use
   **Dismiss Reminder** or **Dismiss _n_ Reminders**. Use **Dismiss All
   Reminders**, or **Dismiss Shown Reminders** in a filtered view, where offered.
3. Open the record in **History** to inspect it later. Use **Return to Needs
   Attention** if you want the reminder back. A changed result can also bring
   it back automatically.

Dismissal leaves records, existing Undo eligibility and retained data intact.
**Clear Finished** in the queue clears settled cards, while active and waiting
work stays in the queue. Traverse's Trash shortcut shows the sessions it
recorded from macOS Trash. Use a group's Restore action only after checking
where the items will return. See the [operation reference](features.md#file-operations-and-recovery).

### Private copy storage on an external APFS volume

In **Drives**, select an eligible mounted external APFS volume, then choose
**Private Copy Storage…** in **Overview** or **Volumes**. The volume root
must be writable and owned by your account, with ownership enabled. Confirm
**Set Up** to create one private staging location on that volume.

Eligible folder copies and groups of regular files to unused names can stage
there. Existing recovery data stays where it was recorded. If Traverse cannot
verify the configured location, it stops the eligible copy and asks you to
reconnect or verify the drive. To undo an eligible copy after relaunching,
reconnect the same volume and open **Undo** in Operation Recovery. Traverse
rechecks the recorded drive, staging area and copied items before changing them.

Formatting or repartitioning a mounted physical drive remains a Disk Utility
workflow. For the limits of device health, benchmarks and image tools, see
the [drive reference](features.md#drives-and-benchmarks).

## See what changed in a storage analysis

1. Right-click a local folder or drive and use **Analyze Storage…**. Start in
   **Overview** and choose **File Type**, **Purpose**, **Map** or **Ring** to
   see which groups account for the measured space.
2. Use **Largest Files** to find what is consuming space. Combine a type or
   extension, a filename filter and **Minimum Size**. Choose **Logical** for
   file length or **Allocated** for measured filesystem allocation. Unknown
   sizes remain separately reported.
3. Reopen a saved result to see its original date. After a compatible
   **Refresh** of the same folder, **Change Since Previous Scan** compares
   the previous and current observations. Use **Increases**, **Decreases**
   or **Show Changes** on a recorded folder to see what moved the totals.
4. Choose **Copy Changes** or **Copy Breakdown** to keep the scoped result for
   review. These commands use the saved measurements. **Refresh** checks for
   changes and can reuse eligible observations. **Scan Every Folder** requests
   a complete traversal.

Hard links, clones, snapshots and incomplete access affect how much space
could be reclaimed. **Forget** removes the dated result from Traverse. It
leaves the files on disk. See the [analysis reference](features.md#storage-analysis).

## Check macOS access and app information

Use **Settings → Permissions → Check Folder Access** to see the latest
completed check for Desktop, Documents and Downloads. You can act on any
denied folder and check again. **Open Full Disk Access…** opens System
Settings, where you control the grant. Folders already accessible work with
your existing macOS permissions. Finder's **Services → Open in Traverse**
offers a shortcut for selected folders.

**Help → Diagnostic Details…** includes the latest recorded access check
when available. Review any details before sharing them in a report.
**Help → About Traverse** includes **Third-Party Licenses…**. If you see
the update confirmation, choose **What’s New…** to read the versioned notes
or use the checkbox to turn off future confirmations. Its GitHub and Buy Me
a Coffee links are optional ways to support the project.

**Help → What's New…** shows the installed release and its grouped
changes. Use **Release history** for earlier public builds. The first public
version was 0.1.0 (build 93). Early testing used a separate numbering sequence.

[Changelog](../../CHANGELOG.md) · [Wiki walkthroughs](https://github.com/Respawn-Studios/Traverse/wiki) · [Privacy](../../PRIVACY.md)
