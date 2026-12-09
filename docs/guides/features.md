# Using Traverse

Traverse is a Mac file explorer for Apple Silicon and Intel with macOS 15 or
later. This guide describes current source; a downloaded release
has its own feature set in its release notes. Start with the
[main README](../../README.md) for downloads, setup and community links.

## Highlights in Traverse 0.6.1

- **Live Theme Studio & Per-Section Liquid Glass:** Customize Solid and Liquid Glass themes globally or per section (Title and Tabs, Navigation Bar, Sidebar, File Canvas, Status Bar, Editor Chrome, and Cards/Popovers) with independent transparency sliders, an automatic WCAG AA readability guard, palette-preserving preset switching (preserving your Solid/Glass choices), theme presets right in Initial Setup, and live themed previews across Onboarding, Settings, Tours, and Sidebar Customization.
- **Enhanced Default Folder App & Desktop Double-Click Integration:** Setting Traverse as the default folder app (`NSFileViewer`) routes Show in Finder actions and optionally opens Desktop folders, mounted drives, and aliases on double-click (hold Option while double-clicking to open in Finder). Includes separate **Restore Previous** and **Restore Finder** actions plus a running-browser notice reminding you to quit (`Cmd+Q`) and reopen already-running browsers such as Chrome or Safari so macOS refreshes their cached `NSFileViewer`.
- **Upgraded Finder Color Tags & Prominent Properties Header:** Attach standard or custom color tags directly to files and folders, search tagged items globally via Spotlight (including hidden folders such as `.codex` when Show Hidden Files is enabled, while keeping sensitive paths like `.ssh` excluded), and automatically tint tagged folder icons with their primary Finder tag color (configurable in Settings -> Appearance -> File List). The Properties window (`⌘I`) now shows the file or folder's native icon, bold name, kind, and parent location prominently at the top and in the window title bar.
- **Sidebar Customization with Custom Icons:** Add custom SF Symbols or custom image icons (PNG/JPEG/TIFF/WebP/HEIC/ICNS) to sidebar items and custom categories, drag and drop items freely, and enjoy passive monochrome selection when focus leaves the sidebar.
- **Operational App Logs v2 & Automatic Redacted Crash Breadcrumbs:** Opt-out rolling daily operational logs (`app-logs-v2/`, 1/3/7-day retention defaulting to 3 days, 16 MiB rolling cap) record app actions and function traces locally with Strict (default), Balanced, or Off privacy redaction. When preparing a Crash Report, Traverse can automatically append recent redacted pre-crash breadcrumbs (with a live toggle in Crash Reports & Feedback) without modifying the underlying native capture.
- **Unified Automatic Storage Hygiene:** Non-blocking launch, shutdown, and manual (**Clean Temporary Caches Now** in Settings -> General) maintenance automatically cleans finished Sparkle `.dmg` update downloads, cloud Quick Look/transfer/draft caches (7-day TTL and 256 MiB cap), orphaned Storage Analysis SQLite sessions, stale Git review checkouts, dead `OpenWithPreferences` entries (preserving unmounted external volumes), orphaned custom sidebar icons, and expired operational logs.

## Highlights in Traverse 0.6.0

- **9 Direct Cloud Storage Providers + SFTP/SMB:** Connect Google Drive, Microsoft OneDrive, Dropbox, pCloud, kDrive, Koofr, WebDAV/Nextcloud, Seafile, and S3-compatible object storage directly in the public edition, with zero-prompt cross-pane drag and drop, live status-bar progress, inline cloud rename, Quick Look, and direct editing in Traverse Editor.
- **Native Miller Columns & Finder Ergonomics:** Switch any pane to `Columns` view for cascading AppKit Miller Columns with Quick Preview, choose a **Finder** or **Explorer** experience preset in Setup or Settings, organize files with prominent **Finder Color Tags**, customize sidebar categories/icons/colors in **Customize Sidebar…**, and optionally set Traverse as your default folder app (`Make Traverse Default`).
- **Mini-IDE Editor & 2-Column Git Workbench:** Edit with live multi-cursor typing (`Option+Click`), Git `HEAD` diff gutter bars, code minimap (`Option+M`), inline regex Find Bar, Quick Script Runner, XML/TOML/YAML formatters, and a 4-page **Welcome to Traverse Editor** visual walkthrough. Manage Git status, staging, commits, amends, branches, stashes, pull, and push in the 2-column Git Workbench.
- **Full-Drive Storage Analysis, Rust Duplicates & Drive Tools:** View automatic hover summaries and run Storage Analysis across all local drives including Macintosh HD (preserving privacy/credential/cloud exclusions), explore interactive Treemap and multi-ring Sunburst charts with Smart Cleanup and exact duplicate detection, edit POSIX permissions/locks/tags/Open With in Properties (`⌘I`), batch-rename with `⌘⇧R`, and run guarded **Quick Format & First Aid** from Drives or the right-click menu in This Mac.

## Workspace and navigation

Use up to four panes in one workspace, each with its own tabs, history, view,
sort, filter and selection. Keep a destination visible while you browse a
source, move a tab to another pane, or use Copy/Move to Other Pane for an eligible
local selection. Local-to-server uploads and server/archive-to-local copies
use the supported transfer route for that selection.

Hover over a pane divider for **Swap Pane Sides** and **Balance Pane Sizes**.
The controls straddle the centre of the divider between the two panes under
the pointer. Short dividers put extra actions in **More Pane Actions**.
Drag an exposed part of the divider to resize. A swap carries the two adjacent
panes' tabs, selection and focus with them, including
when the divider runs alongside a stack of panes. Use **Stack Panes** or
**Place Panes Side by Side** to change the split in place when both sides fit.
The View menu and Find a Command act on the sides of the active pane's divider.
Choose **Enlarge Active Pane** or **Shrink Active Pane** to resize by one step
using the keyboard. Set your own keys for those commands in Keyboard Shortcuts.
**Compare Folders** appears
between two different local folders. Select one file in each pane to get
**Compare Selected Text Files** in the same spot. The diff follows the displayed
pane order.
With a local selection, the divider’s Copy action names its receiving pane and
folder. It uses the same conflict review, progress and Undo as Paste.

**Link Pane Navigation** follows the same subfolder in the other pane when
both contain it. It works in either direction and is handy beside a different
Git checkout. If the other side has no matching folder, it stays where it is.
Turn the link off from the divider or View. Leaving either starting folder's
tree or switching to another tab also turns it off.

Use **View → Select Matching Item in Other Pane** to reveal and select a row
with the exact same name and kind. Keep the other pane's selection empty.
The source keeps keyboard focus. The divider offers the same action for
matching folders and other items outside its supported text comparison.

Details, List and Icons offer different ways to scan a folder. Breadcrumbs,
editable paths, Back/Forward and Up keep navigation close to the files. Saved
folder views and workspace profiles let you return to a familiar arrangement.
A restored location can still need access or a fresh server connection.
The address keeps nearby parents visible as space permits. Click the small
blank area at its end or use the pencil to type an address.

Pin folders in the sidebar and reorder categories, Places and saved locations
by dragging their names or using Move Up/Move Down. Resize the sidebar with its
divider, collapse it through View or the divider, and restore it with the footer's
Show Sidebar button. Its previous width, expanded sections and order are kept.
Beyond the minimum readable width, the sidebar follows the divider and
gradually blurs as it approaches the edge. Reverse the drag to restore it
under the pointer. The editor sidebar uses the same motion, with reduced
effects when macOS asks to reduce motion or transparency.

Quick Look, Properties, Open With, sharing and Reveal in Finder remain available
for eligible selections. Copy Names, Copy Path and Copy Relative Paths help you
reuse a selection in another application.

For one local file, open Properties and choose **Calculate SHA-256** to check
its contents. Copy the result or paste a trusted SHA-256 into the comparison
field. Opening Properties alone does not read the file's contents.

Icons view can show real thumbnails for local PNG, JPEG, GIF, TIFF, BMP, WebP,
AVIF, HEIC, HEIF, ICO, ICNS, PSD and PDF files up to 16 MiB. Preview uses the
composite image in a Photoshop file and the first page in a PDF.
Word, Excel, PowerPoint and OpenDocument packages can show a thumbnail already
embedded by the document app. If Traverse cannot use it, you will see the file's
type icon. The selected-file Preview pane also opens AVIF, ICO, ICNS and PSD and
can use the macOS renderer for Office documents where available. For ODT, ODS
and ODP it shows the embedded thumbnail when the document includes one. Use
the zoom and Fit controls to inspect these images in the pane. For supported
UTF-8 source files up to 64 KiB, Preview shows selectable text using the editor's
syntax colors. **Edit in Traverse** opens eligible local APFS source files in
the editor. Press **F6** to move from the file list to the Preview text and
then to its Edit button. You can also use the File menu while Preview has
keyboard focus.
If the file changes after Preview reads it, use **Refresh** to check the same
selection again. Preview offers its actions after the new check completes.
HTML is shown as source text without loading its resources.
Binary `.plist` files up to 64 KiB can appear as selectable XML in Preview.
For an eligible local file, **Edit an XML Copy…** creates a new local
`.plist` with owner-only access and opens it in Editor. The original keeps
its binary format. The command is available when the XML preserves the
property-list values.
Standalone local `.gz`, `.bz2`, `.xz` and `.br` files can show read-only UTF-8
text in Preview, up to 128 KiB compressed and 64 KiB expanded. XZ and Brotli
Preview each support one stream. Supported compressed TAR files open in the
archive browser.
Local WebAssembly version 1 core modules (`.wasm`) up to 256 MiB can show a
read-only section layout and bounded export list. Preview reads the section
headers and export declarations without running module code.
Choose **Show thumbnails in Icons view** in **Settings → General**.
Cloud folders keep their type icons. Select a file and open Preview to check
its availability. Online-only files also show a cloud badge. The footer counts visible items macOS
reports as online only. Choose **Online-Only Items** in the folder filter menu
to show just those items alongside any filename filter. Turn it off in the
same menu to see all matches. Right-click an online-only file and choose
**Show Download Options** to go straight to its Preview. Ordinary Open goes
there too when you've chosen Traverse as the text editor for that file type.
For an eligible iCloud file, **Download from
iCloud** asks macOS to make it available. Preview shows whether iCloud has
queued the file, started downloading it or reported an older local copy.
Use **Get Latest Version** when an older copy is on this Mac and no download
is already in progress.
It updates in place when macOS reports the latest version is ready, including
from a search result. If it takes longer, use **Check Download**. If iCloud reports a failure, use
**Retry Preview** or open the selected file's location with **Reveal in Finder**.
For other providers, use **Reveal in Finder** to manage the download. Preview
checks the same file when you return to its window and selection. Use **Check
Availability** again if the provider needs more time. If iCloud makes a
download available, that check gives you the matching download button.
For eligible text up to 64 KiB, **Preview Older Text** lets you read the
downloaded copy while the latest iCloud version is still available to request.
After viewing older text, choose **Get Latest Version**. When Preview confirms
changed text for the same file, **Compare Versions…** opens a read-only diff of
those two copies.
The Preview labels that copy as older and gives you **Get Latest Version**.
When a file becomes available, its row in the open folder updates in place. It leaves the
**Online-Only Items** filter when that filter is active. In recognized cloud
locations, already downloaded files preview immediately. Preview uses local contents
for UTF-8 text, supported images, the first page of PDFs and embedded document
thumbnails. Press **Space** on a single recognized cloud file to open this
Preview, then press **Space** again to close it. With focus in a read-only
text preview, **⌘F** finds text in the displayed file. With a mixed selection,
system Quick Look shows the eligible local items and skips the cloud files.
Open **Properties** on one item to see the cloud status macOS reports when
you open the panel. Recognized cloud folders and already downloaded files
also offer **Cloud Availability…** in their context menu. You can use it on
a file and folder selected in the same location. For iCloud, the
report can show downloads, uploads and unresolved
versions. On macOS 26 and later, a single file also shows when macOS reports
that its iCloud sync is paused. Properties also shows **Excluded from sync**
when macOS reports that an item is local only. For other recognized sync
locations, it shows local data or online-only availability. Opening Properties
leaves the item's data in place.
Select several items in the same cloud folder and open **Properties** for a
summary of what is on this Mac, online only, pending or unavailable. Switch
between the inspected items to see their individual status. **Show availability**
filters the item picker by status and keeps the original selection intact. Each folder counts
as one item and its status covers the folder itself. Properties can also show
reported iCloud status for up to 16 items in an ordinary-looking folder, such as
Desktop or Documents. **Check Availability** updates those details in place without
requesting downloads or clearing the item you're inspecting. Choose **Reveal
in Finder** beside the item's cloud status to use the sync app’s Finder controls.
Properties checks the same item's availability once when you return.
For one eligible file, Properties offers **Download from iCloud** or
**Get Latest Version**. Select up to 16 items in one folder to request their
eligible iCloud files together. macOS handles the downloads. **Cloud Availability…**
can check up to 256 selected items in the same folder. If you stay in that
folder, the listing updates as Properties sees those downloads finish.
Use the cloud button beside the selection count to open availability or
download options for the selected items. With nothing selected in a
recognized cloud folder, the same button checks that folder's availability.
When a group of files includes an online-only item, you can also reach that
report from the selection's **Show Download Options…** menu.
**Stop Requests** stops sending any remaining requests. Downloads already
requested can continue. Properties checks availability briefly after a request
and keeps the current item visible. **Stop Checking** ends those checks.
Use **Check Availability** again if macOS needs more time.
For one current, downloaded iCloud file, **Check iCloud Versions** shows the
current version and earlier version dates already reported on this Mac.
When macOS reports a conflict, the same check lists the available conflict
dates. Each entry shows whether its contents are local and the version’s
author when macOS supplies a name.
For a current, downloaded file without a reported conflict, choose
**Check iCloud for Earlier Versions** to ask iCloud for additional version
dates. The check reads version details without downloading their contents.
For one shared iCloud item, Properties also shows the role and access level
macOS reports for your account.
Ordinary Open shows a preview of supported downloaded UTF-8 text when Traverse
is your chosen editor for that file type. Choose **File → Edit a Local Copy…**
to check the source and open the save dialog in one step. You can also start
from Preview. The new file opens in the editor after it is saved to a writable
local folder. Traverse keeps the original intact.
If there is one other pane showing an eligible local folder, the dialog
starts there. You can choose another folder before saving.
Quarantined source files remain available for preview.
If a folder needs downloading before Traverse can list it, use
**Open in Finder** to load its listing. Traverse checks the same folder
once when you return. Use **Retry** if the provider needs more time.
If a listing stops partway through, loaded items stay visible. Use the
footer’s **Retry Listing** or **Open in Finder** to continue from that folder.
If a preview fails to load, **Retry Preview** tries the selection again.

Use **Go → Connections → Open Cloud Folder…** (`⇧⌘I`) to browse a specific
sync folder. The same command is available by right-clicking **Locations**.
The macOS picker starts in your current cloud folder or near the system’s
CloudStorage folder. Look for iCloud Drive or your sync app under Locations
in the picker’s sidebar. The connection catalog also offers named sync
drives for iCloud, Google Drive, OneDrive, Dropbox, and Box.
Select **Remember folder access on this Mac** to put that folder in Traverse's
sidebar for next time. Recognized cloud folders have a cloud icon when pinned
or remembered. Right-click empty space in the folder you opened and choose
**Cloud Folder Availability…** to check the folder itself. The command is
available for that visit even when you chose a custom sync location. Its
status depends on what macOS reports.
Back and Forward keep this context between folders you already opened within
the same choice. Traverse checks the folder again before returning to it. If
you leave that choice or the folder was replaced, choose **Open Cloud
Folder…** again from the Locations menu.
In a custom sync location, select one file and choose **Cloud Availability…**
to view its reported status in Properties. **Check Availability** checks the
same selection again. During that visit, **Preview** can show available text
up to 64 KiB in a read-only pane. Use Finder or your sync app to manage
downloads there.

In a named iCloud Drive tab, **Preview** also opens supported, available
text in place. **Edit a Local Copy…** saves eligible text as an owner-only
draft in a local folder you choose. Edits to that draft stay local.

**Search This Folder** in an explicitly chosen sync folder or drive checks
names in that folder and its available subfolders. Open a result to show the
file in its folder or enter the matched folder. **Open Containing Folder**
can also reveal up to 16 checked results from the same folder together. If a
folder or selected file was replaced, run Search again or choose the drive
again.

To open a folder from the desktop or Finder, select it and choose **Finder →
Services → Open in Traverse**. Assign your own shortcut in **System Settings →
Keyboard → Keyboard Shortcuts → Services**. Desktop double-clicks still go
through Finder. [Using Services on macOS](https://support.apple.com/en-ge/guide/mac-help/mchlp1012/mac)

In a qualifying Preview, use **Default Folder App** in Setup or **Settings →
General** to change how macOS opens folders from other apps. Review the
change in the confirmation. **Restore Previous** can return folder opening
to the app macOS was using before the change.

The direct edition uses the file permissions macOS already gives Traverse.
During setup, **Choose Access → Full Disk Access** opens the macOS settings
for broader access to protected locations. macOS shows which grants are
available and applies the choices you make there. The same link is available
later in **Settings → Permissions**, where you can also remember a location
for easy access. A denied folder may also offer **Full Disk Access…** beside
**Retry**. Review access in System Settings, then return and retry. You can
grant access to individual folders when macOS asks. **Check Folder Access**
reports whether Traverse could open Desktop, Documents and Downloads and
shows when that check finished. Accessible folders are ready to use.

### Cloud provider connections

On **This Mac**, click **+** beside **Network Storage**, or choose
**Go → Connections → Add Network Connection…**. Browse the grouped catalog or search by
provider or protocol, then continue to its setup. Search for **WebDAV** to
see the compatible presets, or **Samba** to find SMB. The catalog identifies
read-only presets and the sign-in method where it affects available actions.
Use **All Types** to narrow the catalog to servers, cloud accounts, synced
folders or object storage. **Connections** returns to your last filter.
**Use Server Address…** fills SMB, SFTP or read-only WebDAV setup from a pasted
address. An SMB server address can omit the share, which you enter on the setup
page along with your account. **Back** restores your catalog filter and selection.
Use **Find Nearby Servers** to look for SMB or SFTP services advertised
on your local network. Choose a server to fill its host and port, then enter
the share or account in the usual setup. macOS may ask for Local Network
access. You can always use a server address directly.

#### Synced drives

On builds that use your Mac account’s existing file access, choose
**iCloud Drive → Open Drive** to open the local iCloud Drive directly.
If macOS doesn’t provide access to the usual location, Traverse opens the
folder picker. macOS handles the Apple Account and file availability.
The direct shortcut lasts for the session.

In **Synced Folders**, choose **iCloud Drive**, **Google Drive for desktop**,
**OneDrive on this Mac**, **Dropbox on this Mac**, or **Box Drive**. Select the
drive’s top-level folder. On builds using your Mac account’s existing file
access, Traverse starts with its own folder picker. Choose **Use System
Picker…** if you need macOS to grant folder access.
Browse it like other folders with tabs, Back, Forward, and Search. It appears
under **Locations** and **This Mac → Network Storage**. Choose **Remember
access** in the picker to keep the drive and its name on this Mac. Traverse
checks its folder when you open the drive or switch back to its tab. Inside
that tab, the address bar starts at the named drive. Click an ancestor
breadcrumb to go directly there while keeping the chosen drive context.
If a remembered drive is temporarily unavailable when restoring **Last
Session**, use **Try Again** in the footer when it returns.
Use **Open in New Tab** on a checked child folder to keep the same named
drive in the new tab. The original tab stays open.
Right-click the drive to open it in a new tab, show its checked location in
Finder, rename its Traverse shortcut, or remove the shortcut. Renaming the
shortcut keeps the provider and its files as they are. Use **Settings →
Permissions** to forget remembered folder access.
Use **Hide Online-Only Files** in the tab’s filter menu to keep available
files and folders in view. The filter stays with that folder visit.
In a named synced drive, **File → Copy Available Text to Local Pane…**
saves one available UTF-8 text file up to 64 KiB. **Copy Available File
to Local Pane…** saves the data from one available PNG, JPEG or PDF up to
16 MiB. Use the pane divider or drag the selected file onto the ordinary
local pane in the same window to open the same Copy review. Choose a
receiving pane on the APFS volume that holds Traverse’s private operation
storage. The new file has owner-only permissions. The original and its
metadata stay in the synced drive. Undo removes the verified local copy.
Preview shows supported available images and PDFs up to 16 MiB in these
tabs, including PNG, JPEG and the first image of a GIF. Choose **View PDF
Pages…** to page through a checked PDF snapshot. If the file is online only,
make it available in Finder before previewing it.
If Google Drive for desktop is set to **Mirror files**, choose **Google
Drive Mirror** and select the local directory you configured
for My Drive. Google Drive for desktop manages the sync.
Use the Proton Drive or Custom Synced Folder entries for other installed
sync apps. macOS and the provider’s app handle sync for these connections.

#### Direct connections

Direct Google Drive and personal OneDrive sign-in are available in local
builds configured for those providers. **Synced Folders** opens iCloud Drive,
Google Drive for desktop, or OneDrive on this Mac when the provider manages
the drive through macOS.
The footer puts longer selection metrics on a second line when the account,
quota and actions need more room. Hover over a metric to read its full text.

For an eligible Google Drive file shortcut, choose **Show Shortcut Target
in My Drive**. Traverse opens its checked containing folder in a new tab,
with the exact target selected and its name as the initial filter. Choose
**Clear Search** to return to the full folder listing.

Open **Properties** on a photo or video in My Drive or a Shared Drive to see
reported dimensions, camera details, rotation or duration when available.
The footer keeps the checked dimensions and duration beside the selection.

**Version History…** on a Google Doc, Sheet, or Slides file shows the dates,
reported editors, and publishing status that Google supplies. When Google
allows downloads, choose **Export a Version as PDF…** to request a link for
one version and open it with your signed-in browser.
For stored files, the history also shows the editor Google reports, when
available. The footer keeps the number of versions shown for your selection.

With the Google Docs editing pilot enabled in Development, Traverse can
edit one short paragraph with supported formatting. It can fill a blank
paragraph, clear an inherited paragraph, or preserve uniform bold, italic,
or bold italic formatting when Google reports the underlying style.
Google checks the opened revision before accepting the save.
If a save is unconfirmed, use **Review Google Doc Edit**. Traverse can offer
**Dismiss Local Record** after checking that the document has changed since
the attempted save. Dismissing clears the reminder on this Mac.

For **OneDrive Personal**, give the connection an optional name and select
**Keep me signed in on this Mac** to reopen it from **Locations** or
**This Mac → Network Storage**. The footer shows the account and storage
information Microsoft reports. **Switch Account…** opens another sign-in
with its own choice of name and saved access. Use **Check Storage** in the OneDrive folder actions to
refresh the quota.
Open **Version History…** for the reported editor of each earlier version.
The footer keeps the count with the selected file and shows reported Recycle
Bin usage while browsing with no selection.
Select a folder to see how many immediate items Microsoft reports. The
count appears in **Get Info** and the footer when available.
For a file up to 16 MiB with a reported checksum, choose **Compare OneDrive
Checksum…** and select a file already on this Mac. The report checks the local
size and the available QuickXor or SHA-1 checksums. OneDrive supplies only
metadata for this comparison. The footer keeps the result for the selected
file until the selection or listing changes.

When the Dropbox API connections are configured, the catalog shows
**Dropbox App Folder** and **Personal Dropbox** separately. Give a connection
an optional name and save its sign-in to reopen it from **Locations** or
**This Mac → Network Storage**. **Switch Account…** opens another account
with its own saved-connection choice.
In a new Personal Dropbox sign-in, select **Allow text edits this session**
to save a local draft back to its checked original in your Dropbox home
or an eligible nested folder. Traverse checks each folder along the path
and refuses reported sharing or locks. Normal Save updates the draft on
your Mac. **Save Changes to Dropbox…** asks for confirmation, and Dropbox
refuses a changed revision. Check an unconfirmed save in **Dropbox Activity**.
Opening a saved sign-in leaves this session-only option off.
**Compare Dropbox Checksum…** checks the selected version against a separate
local file of up to 16 MiB using Dropbox’s content hash. The footer shows
the result for the current selection. The comparison reads only the local
file and Dropbox’s reported file details.
SMB and SFTP have **Basic**,
**Advanced** and **Extra** pages. Object storage shows the options supported
by the selected service. Seafile and WebDAV connections that support saved
sign-in keep the optional name and Keychain choice under **Extra**.
Select **Keep me signed in on this Mac** to open a saved Nextcloud, ownCloud
Server, ownCloud Infinite Scale, OpenCloud app-token, identified WebDAV, or
identified Synology NAS connection from **Locations** or **This Mac → Network Storage**.
In builds that offer these direct providers, you can save several named connections
to the same service. Right-click a saved entry to manage its name, add another
connection, or forget the selected sign-in. Closing a tab leaves its saved entry available.
For WebDAV routes with an entered password or app token, use **Test
Connection** to check access to the chosen collection before opening a tab.
The test leaves the sign-in fields in the form. **Connect** opens the tab
and uses your Keychain choice.
For S3 storage, **Test Connection** checks the configured bucket and folder
prefix with one bounded read before you connect.
For Amazon S3, enter the expected 12-digit bucket owner under **Extra** to
ask AWS to check the account when you browse. A key without a session token
can be saved along with the bucket, prefix and name. The chosen upload mode
returns where the edition and service support it. Reopen saved connections
from **Locations** or **This Mac → Network Storage** and right-click a shortcut
to rename or forget it. Making a second connection leaves the first one available.
For Seafile, **Check Server** confirms that the entered address responds as a
Seafile installation and displays its reported version. Account sign-in
and verification are separate. A saved Seafile connection opens from
**Locations** or **This Mac → Network Storage**. The footer shows the checked
account and can check its storage. Use **Switch Account…** for another sign-in.
In the private Preview, open the connection form to enable writes for that session.
For Nextcloud browser sign-in, classic ownCloud Server, OpenCloud and
ownCloud Infinite Scale, **Check Server** reads the entered installation’s
public status without account credentials. It shows the reported version or a
maintenance, setup or upgrade message. A classic ownCloud server can hide its
public version.
For Nextcloud and classic ownCloud Server, select **Browse without changing
server files** for a read-only connection. Traverse keeps that choice on
reconnect and with any saved sign-in for that connection. The footer shows
the verified server account. **Check Storage** adds the current folder’s
reported usage when the server supplies both amounts.
You can give a cloud connection a name for its open tab. For saved WebDAV,
Seafile, Dropbox, Google Drive and OneDrive connections that support this option,
Traverse keeps the name alongside the sign-in in Keychain and shows it when
the account reopens.
Open connections appear in Network Storage. Right-click the empty section
to hide it, and use **View → Show Empty Network Storage Section** to restore it.
Right-click an open cloud connection there and choose **Name This
Connection…** to change its display name. Leave the field blank to use its
default name. Your saved sign-in keeps its saved name.

Choose **Go → Connections → Connect to Cloud Storage…** to open a connected tab, sign in
to a provider, or choose a folder managed by macOS. A provider connection uses
the service directly and opens its files in a Traverse tab. The available
commands depend on the provider, account permissions, and current folder.
Hover a connected tab to see its provider and available account or server name.
In a checked My Drive, OneDrive, Dropbox, Seafile or WebDAV folder, or an
Amazon S3 or Cloudflare R2 prefix, **Duplicate Tab** opens that location with
its own listing and the same connected account. **New Tab** does the same
when **New tabs open** is set to **Current folder**.

Local signed Preview builds let you browse files and save checked local copies
from Nextcloud, classic ownCloud, OpenCloud, ownCloud Infinite Scale, standard
WebDAV, Pydio Cells, Seafile, and S3-compatible storage. In a checked Nextcloud
folder with the required permission, you can create an empty folder or text
file, rename or duplicate an eligible file, and upload a single available
local file up to 64 MiB or up to eight files of 4 MiB each. For one file over
16 MiB, the footer shows accepted upload bytes, then Traverse checks the
assembled file. An interrupted upload can be checked from **Copy Activity**.
Use **Upload
Files to Nextcloud…**, Paste, or drop files into the connected tab. **Upload
Folder to Nextcloud…** creates a new folder from one local folder. It accepts
up to four subfolders across two levels, including empty folders, and up to eight
files of 4 MiB each across the group. Traverse reviews the names before
starting and reports how many items it verified. Completed items stay in
Nextcloud if an upload stops. **Copy Activity** shows unconfirmed file copies,
and **Folder Activity** shows unconfirmed folder creations. To check a recorded
file, open its containing folder or a checked ancestor on the same account.
Open the containing folder to check a folder creation. **File Change Activity** shows moves and
renames. With two different folders open in panes signed into the same
Nextcloud account, **Move to Nextcloud Pane…** moves one eligible file under
the same name. Traverse checks the file’s revision, the owned and unshared
folder paths, and the receiving name. If the result is uncertain, open either
folder and check **File Change Activity** before trying again.

You can change **Favorites** from the File menu or context menu and use **Browse Tags…** to
find assigned items. **Edit Nextcloud Tags…** applies or removes an existing
assignable tag on an eligible file. The sheet shows which tags are applied
and notes that server rules may run when tags change. **Nextcloud Details**
shows the server's reported lock times and sharing types. When Nextcloud
reports sharing on a selected account file or folder, Traverse can check counts
for shares created by the connected account, including public links with an
expiry. The report doesn't include recipients, passwords or link addresses.
Select a checked file and choose **Nextcloud Comments…** or **Comments…**
in the footer to view up to ten comments. Traverse shows the reported
author and unread state when available. Viewing leaves the server’s read
marker in place.
**Nextcloud File Activity…** shows up to 16 recent events the server reports
for the selected file, with dates when available. The footer shows the
reported count until you change selection. The report reads activity
metadata without opening the file.
**Add Nextcloud Comment…** posts one short, plain-text comment to the selected
file when server changes are enabled. Nextcloud may update its read marker
or notify people. Traverse checks the returned comment before confirming
it. If verification stops, open **Comments…** and review the thread before
posting again.
For a selected account file, **Copy Existing Public Link…** lets you choose
a view-only link already reported by that Nextcloud installation. The sheet
shows its label and any reported expiry. **Copy Link** checks the same link
again before copying its address. Creating or managing links stays in Nextcloud.
In an open Nextcloud folder, choose **Go → Recently Modified** to see up to
100 files from that folder and its subfolders, newest first. Open a result to
go to its checked containing folder.
**Go → Shared with Me in Nextcloud…** shows eligible direct shares. Choose a
share to open its current mounted folder in a separate read-only Traverse
tab. A shared file is selected in its containing folder.
In the OpenCloud or ownCloud Infinite Scale Personal space,
**Go → Project Spaces…** opens an available project in its own read-only tab.
In an OpenCloud Personal space, **Go → Shared with Me in OpenCloud…** lists
eligible direct shares. **Open in Browser** checks the selected share again
and opens the server’s signed-in file or folder page.
Select a Personal-space file or folder and choose **OpenCloud Sharing
Details** to see how many grants the server reports for that item
and each parent. Inherited or unreported access can still apply.
Use **Trash** from the **Go** menu to view deletion dates and original
locations in an OpenCloud Personal or Project Space, or in an ownCloud Infinite
Scale Personal space. This view supports browsing and Properties.
In local Preview and Development, signing in with an app token lets you create
an empty folder at an eligible OpenCloud Personal root or in an eligible
ownCloud Infinite Scale Personal folder. OpenCloud browser sign-in opens a
read-only session. Traverse reports the server's acknowledgement and the visible name.
**Folder Activity** can check the current name after an interrupted request.
In OpenCloud and ownCloud Infinite Scale, a nested Personal folder request
can also be checked from the Personal root. Traverse checks the recorded
parent and shows what currently uses the name. The original request stays
in Activity for you to review.
Saved Preview sign-ins are specific to that Preview profile. Open **Cloud
Storage** from a disconnected tab to reconnect in that same tab.
In an OpenCloud or ownCloud Infinite Scale Personal or Project Space, select
an eligible file or folder and choose **Open in Browser** or **Copy Private
Link**. Use the Go menu to open the current folder in the web interface.
Traverse checks the current server, item and link, and rechecks membership in
a Project Space. The link uses existing access in the server’s web interface.
At the root of an OpenCloud Personal or Project Space, or an ownCloud
Infinite Scale Personal space, choose **Go → Find by Name** for that
provider. The results show metadata. Open a result to go to its checked
current folder. Recent changes may take time to reach the server’s index.
Use **Open Folder in New Tab** on a checked Nextcloud, classic ownCloud,
OpenCloud, Infinite Scale or standard WebDAV folder to browse it alongside
the original tab using the same sign-in. A Project Space folder opens
read-only and rechecks access to its project when refreshed.

In a checked Nextcloud folder, ownCloud Server folder, or OpenCloud or ownCloud
Infinite Scale Personal or Project Space, **Download…** can save one eligible server
file up to 256 MiB as a new local copy. Files above 16 MiB use private local
staging. Traverse checks the selected file’s identity, version and length,
then verifies the received bytes before creating the local file.

Standard WebDAV connections, including Pydio Cells, Koofr, pCloud, Infomaniak
kDrive, Fastmail Files, Hetzner Storage Box and Synology NAS, can save one
supported file up to 256 MiB.
Use a dedicated app password to connect to [Koofr](https://koofr.eu/) over
WebDAV. Its official mark identifies the connection in Traverse.
Traverse checks the server path, strong ETag and length before and after the download. Use
**Download Folder…** for eligible folders with up to 16 files, eight
subfolders, four levels, and 64 MiB total. Traverse checks the complete listing
again before creating the local folder. Project Space downloads also recheck
the signed-in account’s project membership and the IDs on the selected
folder and its contents.

In Development, choose **Allow new files and folders here** on a **Custom
WebDAV** connection. Traverse checks the signed-in account, the exact
starting collection and permission to add a child. Use **New File…**,
**New Folder…**, or upload one local file up to 4 MiB under an unused name.
**Edit a Local Copy…** opens eligible text, including files without an
extension. **Save** updates that local draft. **Publish to WebDAV…** creates
a separate checked file and can suggest an extension from the draft.
You can remember this permission for the same collection and account.
Use **Copy Activity** or **Folder Activity** to check an unconfirmed request.

Choose **Infomaniak kDrive** for a plan that includes WebDAV. Enter the numeric
kDrive ID from the web app, your Infomaniak email, and a dedicated app password.
Traverse connects to that drive for this session. [Infomaniak setup guide](https://www.infomaniak.com/en/support/faq/2504/sync-kdrive-via-webdav-on-macos).

Development builds also offer separate **Koofr API** and **Infomaniak kDrive
API** connections. Koofr API uses an app password and opens the account’s
primary storage. Its footer shows approximate storage use when Koofr reports
both values. **Allow creating files and folders at the storage root** enables
**New Folder…**, **New File…**, and **Upload Files to Koofr…** there for unused
names. Upload one local file up to 16 MiB, or up to eight files at a time at
the root, each up to 4 MiB. The footer shows progress while Traverse reads
back a larger upload to verify it.
**Allow new files inside writable folders** enables **New File…** and one
upload or named copy at a time in a checked folder. The same single-file
limit applies to local uploads there. Existing connections keep
the permissions granted when they were saved. **Edit a Local Copy…** opens
UTF-8 files up to 64 KiB from your primary storage. **Publish to Koofr…**
creates a separate file in the current folder when new copies are enabled.
**Save** updates your local draft.
With original text saving enabled, **Save Changes to Koofr…** updates a
checked `.txt` file. Enable it separately at the storage root or inside
folders. Koofr checks the opened file’s size, modified time and hash before
accepting the edit. Once the save and refreshed listing
agree, you can keep editing and save again in the same draft. **Koofr
Activity…** can check an uncertain save and open the local copy of the
previous text.
With a compatible local pane beside Koofr, **Copy to Other Pane** can send
those same batches or bring one checked file onto your Mac. You can also
paste or drop local files into the Koofr listing. A verified incoming local
copy can be undone. If a batch stops, earlier verified copies remain available.
Use **Koofr Activity…** to check any copy Traverse could not confirm.
**Duplicate…** creates a checked copy of a selected file at a different
name. If the selected file changes during preparation, reopen the file before
trying the copy again.
With **Allow renaming files in primary storage** enabled on a new connection,
**Rename…** gives an eligible file up to 4 MiB an unused name in its current
folder. Previously saved root-only permission still applies at the root.
**Koofr Activity…** can check an unconfirmed rename at its recorded folder
after reconnecting.
You can also copy an eligible file up to 4 MiB from one checked Koofr pane
into a writable folder in another Koofr pane. The review names the receiving
account and folder. Traverse keeps the original and uses the new file name
you enter in the review.
Choose **Remember this Koofr sign-in on this Mac** to keep a named connection
in Locations and This Mac after closing its tab. Opening it checks the account
and primary storage again. The connection’s menu can rename or forget it.
The kDrive API connection uses an Infomaniak API token and opens the selected
drive. Both new and remembered kDrive API connections can download one
eligible current file up to 64 MiB from a checked private folder, with local
Undo. Larger files show byte progress as Traverse downloads and verifies the
copy. The footer shows reported drive storage when available.
Use **Check Storage** to refresh it.
On a new kDrive API connection, choose **Allow new files and folders in this
session** to use **New File…** in a writable private folder with a complete
listing. **New Folder…** also requires kDrive’s folder creation permission.
You can open an eligible text file with **Edit a Local Copy…** and publish
the editor text as a separate file up to 64 KiB. The filename and extension
are editable. **Allow checked text edits** separately enables saving changes
to eligible original files. Each open file keeps its own checked draft while
its kDrive folder view stays current. Ordinary **Save** updates your local draft.
Use **Upload Files to kDrive…**, paste, or drop up to eight local files of up
to 4 MiB each to create separate copies. In a split workspace you can copy
the same selection from a local pane into kDrive. Each name must be unused.
The footer reports verified uploads, and verified copies stay in kDrive if
the group stops. If kDrive saves a file under a different name, Traverse
reports that name before sending any more files. Use **Copy to Local Pane…**
on one kDrive file, and local Undo to remove that verified download from the
receiving pane.
**Copy to kDrive Pane…** copies one eligible file up to 4 MiB to a different
private kDrive folder in a split workspace, including folders connected through
another account. The receiving connection needs creation access. The review
shows the receiving account and folder and lets you choose an unused filename.
Traverse keeps the original and reads back the copy. If the copy is unconfirmed,
open **kDrive Copy Activity…** from the receiving connection to check it.
Select an eligible private kDrive folder and choose **Download Folder…** or
**Copy Folder to Local Pane…** to copy its tree. Traverse supports up to 16
files and 8 subfolders within the checked folder, with up to 4 MiB of file data
and four relative path components. The verified download uses a new unused
local folder and supports local Undo.
Use **Duplicate…** to copy an eligible file under an unused name in the same
private kDrive folder. Traverse checks the source revision and reads back the
new file.
Choose **Allow renaming files and empty folders** to use **Rename…** on a
checked file within the same private folder. Traverse checks for conflicts
and confirms the same file and content revision under the new name without
downloading it. You can also rename an empty folder you created directly
inside your private space. Traverse checks that the folder is empty before
showing the name field, again before sending the rename, and after kDrive
replies. Case-only renames are unavailable. Use **kDrive Rename Activity…**
to check the current name after an unconfirmed request.
Choose **Remember rename access for this connection** to keep the permission
when reopening a new saved connection. Earlier saved file-rename grants keep
their existing scope.
Choose **Version History…** for an eligible file to see the earlier versions
kDrive reports, including versions marked for indefinite retention. Open an
earlier UTF-8 text version up to 64 KiB read-only. **Download Version…** makes
a marked local copy with Undo for a version up to 4 MiB when kDrive serves
the bytes directly. With creation enabled, **Copy Version in kDrive…** can
save that earlier version under a separate name in the same folder.
Traverse verifies the uploaded bytes and reports the name kDrive used. If
the upload cannot be confirmed, **kDrive Copy Activity…** shows the local
record. Open the recorded folder and choose **Check Result**. If kDrive
returned a file, Traverse checks that exact file and name against the recorded
checksum, even if kDrive gave the copy another name. If the reply was
lost, Traverse can compare what's currently at the requested name. Reopening a
remembered kDrive connection uses browsing permissions by default. Choose
**Remember creation access for this connection** at setup to keep permission
to create separate files and folders on that saved connection. Editing
original files requires a fresh session opt-in.

In a direct **pCloud** Development connection, check the account and storage use in the
footer. **Version History…** shows the available revision dates and sizes.
**Open Read-Only Version** can open earlier text up to 64 KiB when pCloud
supplies a checksum for that exact revision. **Download Version…** saves a
checked local copy up to 4 MiB with Undo. With file creation enabled, **Copy
Version in pCloud…** creates a separate file from a checked earlier version
up to 4 MiB. The current file and its history stay available.
Remembering a new pCloud connection also keeps the explicit choice to allow
creating folders and uploading copies. With that choice enabled on a new
connection, **New File…**, Upload, Paste and dropping local files work inside
owned nested folders. Existing saved connections keep their original access.
Enter a name and extension for a new file, upload one local file up to 16 MiB,
or upload up to eight local files of up to 4 MiB each. One upload review shows
the receiving folder and names. The footer shows verification progress for
single files larger than 4 MiB.
Verified files stay available if the group stops. If pCloud chooses a
different name, Traverse shows it and holds the remaining uploads.
Use **Upload Folder to pCloud…**, Paste, or drop one local folder to create
a new folder in an eligible destination. The local folder can contain up
to eight files of up to 4 MiB each. Review shows the destination and child
names before creating anything. A changed source or name conflict stops
the remaining files. Already verified files stay in the new folder.
**Edit a Local Copy…**
opens a local draft, and **Publish to pCloud…** saves its current text as a
separate file. **Duplicate…** copies an eligible file to an unused name in the
current folder. Traverse checks the copied bytes. During local-file upload,
Traverse shows the actual name pCloud chose when it needs to keep both files.
Use **Rename…** on an empty folder you own to give it an unused name.
If the result is uncertain, pCloud Activity can check the folder’s current name.
When a saved account reconnects, **Activity…** shows its locally recorded
requests. **Check Result** can find the current file at the original requested
name in the recorded folder and verify matching bytes even when the upload
reply was lost. The request stays unconfirmed for review.
**Download from pCloud…** and **Copy to Local Pane…** support one eligible
current file up to 64 MiB. The footer shows byte progress for files larger
than 4 MiB. Traverse checks the downloaded bytes and offers Undo for the
verified local copy. Dragging a file to a local pane supports up to 4 MiB.
On a private folder you own, **Download Folder…** and **Copy Folder to Local
Pane…** can make one checked local copy with up to 16 files, eight subfolders,
four levels, and 4 MiB in total. Traverse checks the folder before and after
downloading its files. A changed folder or occupied local name stops the copy.
Undo applies to the local copy.
Use two panes to copy one eligible file between pCloud and a local folder.
You can also copy a checked file to a second writable pCloud pane. The review
names the receiving account when two accounts are connected.
From **Version History → Copy Version in pCloud…**, choose the current folder
or an eligible second pane when both are available. Traverse can copy one
earlier version up to 4 MiB, including to a second signed-in pCloud account.
The existing file stays in place. Traverse checks the new file in the
receiving folder and records unconfirmed results in the receiving account’s
Activity.
With a writable Nextcloud pane beside pCloud, **Copy to Nextcloud Pane…**
copies one checked file up to 4 MiB into the receiving folder under an unused
name. The receiving folder sets who can access its copy.
**Go → pCloud Trash…** shows the first level of the account’s Trash, including
the restore location pCloud reports when you check an entry.

Choose **Fastmail Files** for a Fastmail plan that includes WebDAV. Enter the
email address you signed up with and a Files (WebDAV) app password to browse
My Files read-only for this session. [Fastmail setup guide](https://www.fastmail.help/hc/en-us/articles/1500000277882-Remote-file-access-WebDAV).
Choose **Synology NAS** under Network Servers for a NAS running the WebDAV
Server package. Enter its HTTPS address, WebDAV port and NAS credentials.
You can include a shared folder path to start there. The default WebDAV HTTPS
port on the NAS is 5006. [Synology setup guide](https://kb.synology.com/en-sg/DSM/tutorial/How_to_access_files_on_Synology_NAS_with_WebDAV).
Use **Check Storage** in the footer to request the available space and usage
the WebDAV server reports for the current collection. A missing value is shown
as unknown.
With a writable local folder open in another pane, use **Copy Folder to Local
Pane…** to review the folder inventory and copy it under its current name.
The command is available for eligible WebDAV, Google Drive, Shared Drive,
Dropbox, OneDrive, Seafile and Amazon S3 folders. Traverse checks that the
receiving name is free and applies local Undo to the completed copy.
You can also drop an eligible Google Drive, Shared Drive, OneDrive, Dropbox
or Seafile folder onto the local pane to open the same review.

With two folders open in the same Nextcloud account, **Copy to Nextcloud
Pane…** can save one eligible file up to 64 MiB under a new name. The receiving
pane shows reading, uploading and verification progress for larger files.
The original stays in its folder. Use **Copy Activity** to check an
unconfirmed request before trying the name again.

With an unshared Nextcloud folder selected and a writable OneDrive Personal
folder open in another pane, choose **Copy Folder to OneDrive Pane…**. Review
the new name and the files to copy. The source can be empty or contain up to
eight nonempty files, each at most 4 MiB, with up to 16 MiB total and no
subfolders. Completed files stay in OneDrive if the transfer stops. Check an
unconfirmed file in **OneDrive Activity** before trying the name again.
The same command copies a checked flat folder between different folders in
one OneDrive Personal account. Open the receiving folder in a separate pane.
The receiving folder must be outside the selected source tree.
To copy a folder beside its original instead, choose **Duplicate Folder…**.
It uses the same file limits, keeps your current tab and retains any unconfirmed
copy in **OneDrive Activity**.
With a writable Nextcloud folder in the other pane, **Copy Folder to
Nextcloud Pane…** copies an eligible unshared OneDrive or Dropbox App Folder
subfolder under a new name.
It accepts up to eight files without subfolders, with the same byte limits.
The original stays in its provider and unconfirmed children appear in
Nextcloud **Copy Activity**.

With separate folders from the same OneDrive Personal account open in two
panes, **Copy to OneDrive Pane…** copies one unshared, checked file up to
64 MiB under an unused name. The receiving pane shows read, upload and
verification progress for larger files. Use **OneDrive Activity** to check
an unconfirmed copy before trying the name again.

With two unshared writable folders from the same configured OneDrive
Personal account open in separate panes, **Move to OneDrive Pane…** moves
one eligible file under its existing name. Traverse checks the selected
version, folder routes, sharing and destination name before submitting.
Both listings refresh after verification. OneDrive manages the receiving
folder’s access. Use **OneDrive Activity** to check the file’s current
location if a move is unconfirmed.
For a selected empty folder, **Move Empty Folder to OneDrive Pane…**
also checks that both parents and the folder report owner-only access, and
reads the folder's child list before submission. Check the same item’s
current location in **OneDrive Activity** if the move is unconfirmed.

In a configured Dropbox App Folder, open a second folder from the same
account in another pane. **Move to Dropbox Pane…** moves one eligible unshared
file or a checked empty folder under the same name after review. Traverse
checks both folders and the selected item again before submitting. Use
**Dropbox Activity** to verify the current location of an unconfirmed move.

Choose **Copy Earlier Version in Nextcloud…** to save a checked earlier
version of up to 4 MiB under a new name in the same Nextcloud folder. The
original and its history remain in place.
Where **Save to Nextcloud Original** is available, **Restore Earlier
Nextcloud Version…** makes the selected earlier text current. It checks
both versions and requests the same short server lock before updating the
original. Both versions must fit within 64 KiB. Nextcloud manages which
versions remain in history. Check an unconfirmed restore in **Original
Save Activity**.
In Development, **Label Earlier Version…** sets the name of one eligible
historical version. Nextcloud may keep named versions beyond its regular
expiry. **Version Label Activity…** can check a recorded request if the
server reply was lost.
In **Version History**, select a supported text version and select **Open as
an editable local draft** before choosing **Open Version**. Save the draft on
this Mac, then compare it with the current original or publish under a new
name in the checked Nextcloud folder.
Use **Download Version…** in **Version History** to save eligible earlier
versions up to 64 MiB on this Mac. Traverse checks the server’s reported
version and verifies the streamed data before creating the local file.
In **Nextcloud Trash**, **Download a Copy from Trash…** saves an eligible
deleted file of up to 64 MiB on this Mac. Files over 4 MiB use private
staging. When the server supplies no strong validator, Traverse checks two
identical reads. **Copy from Trash to Nextcloud Pane…** saves an eligible
file of up to 4 MiB under a new name in a writable pane connected to the
same account. The Trash entry stays available in Nextcloud.
Use **Go → Open Trash in Nextcloud** to open the connected installation’s
Trash in your browser. Right-click a checked file and choose **Show in
Nextcloud Trash** to highlight it there. Nextcloud uses the account signed
in to your browser.
**Open Former Folder in New Tab** opens the current folder at the checked
location reported by Nextcloud. The new tab is read-only, and Trash stays open.
The same action is available in eligible OpenCloud and ownCloud Infinite Scale
Personal Trash entries when their reported folders can be checked.
**Copy to Former Folder…** uses the location Nextcloud reports for a deleted
file. Review the folder and enter a vacant name there. The copy leaves the
Trash entry available. If the folder no longer exists or is unavailable for
writing, choose a different destination through a pane or a local download.
Open Nextcloud Files to check an unconfirmed copy in **Copy Activity**.
**Download a Folder Copy from Trash…** saves a checked deleted folder tree
locally. The copy can contain up to 16 files, eight subfolders, four levels
and 16 MiB total, with up to 4 MiB per file. For servers that supply an
unquoted validator, Traverse checks two identical reads. Local Undo removes
the downloaded copy. The server's Trash stays as it was.

For a Nextcloud text draft, **Compare with Original** can read the latest
checked revision of the same file while its folder is open. **Publish New
Nextcloud Copy** checks the revision you started from before creating a new
name. Ordinary **Save** updates your local draft. In local Preview, **Save
to Nextcloud Original…** reviews one eligible unshared text file of up to
64 KiB. It requires the same checked version and a short Nextcloud Files
Lock lease. Keep the local draft and check **Original Save Activity** if a
request’s outcome is uncertain.

In Development, **Save to ownCloud Server Original…** is available for an
eligible owned, unshared text draft up to 64 KiB. Keep the original folder
open in Traverse. The command checks the original version and requires a
short exclusive WebDAV write lock before sending the edit. Ordinary Save
keeps the draft on this Mac, and **Original Save Activity** can check an
uncertain response without sending the edit again.

OpenCloud Development builds also support saving an eligible text draft to
its original file at the Personal root or one folder directly inside it.
Keep the original folder open. Traverse checks its account, folder, file
revision and reported sharing before saving under an exclusive write lock.

If Nextcloud or ownCloud Server refuses a stale or locked save, Traverse
checks the original after releasing its lock. A verified refusal needs no
Activity review. If the request has an uncertain outcome, keep the local
draft and use **Original Save Activity** to verify what reached the server.

When a connected draft comparison reports different changes in the same
region, select the change and choose **Review Draft Conflict…**. Review
excerpts from when you opened the draft, from the current original, and
from your draft. Keep your draft text or use the reviewed original for the
whole region. A replacement edits the local draft in one Undo step.

In Amazon S3 setup, **Find Buckets…** uses the signing region and credentials
you entered to list one page of eligible buckets. Choose a name to fill the
Bucket field. AWS requires `s3:ListAllMyBuckets` for this request. You can enter
the name yourself when that permission is unavailable or your bucket is on
another page. Connect checks access to the chosen bucket separately.

At the root of an Amazon S3 bucket, choose **Go → Amazon S3 Bucket → Check Versioning**
to see whether Versioning is enabled, suspended, or has never been enabled.
Traverse also shows MFA Delete when Amazon S3 reports it. AWS requires access
to the bucket's versioning settings for this read.

The same menu’s **Block Public Access…** checks the four bucket-level flags
and keeps their last checked count in the footer. It requires
`s3:GetBucketPublicAccessBlock`. AWS also applies account and organization settings.

**Default Encryption…** reads the bucket’s default for new objects, the
S3 Bucket Key setting, and any reported restriction on customer-provided
keys. It requires `s3:GetEncryptionConfiguration`. The footer keeps the last
checked default when AWS reports one. To inspect retention for an existing
object, use its separate Object Lock Status command.

**Lifecycle Rules…** shows the bucket’s reported enabled and disabled rules,
including how many enabled rules expire current or earlier versions,
transition objects, or clean up incomplete uploads and delete markers.
The footer keeps the enabled rule count. Rule filters can limit which
objects are affected. This check requires `s3:GetLifecycleConfiguration`.

**Object Lock Defaults…** reads the bucket’s reported default retention
mode and duration and any default event hold for new object versions.
The footer keeps the last checked default. This command requires
`s3:GetBucketObjectLockConfiguration`.

Select an object with a numbered version in an Amazon S3 folder and choose
**Object Tags…** to see its reported keys and values. Traverse checks the
current version around the tag read. AWS access to that version’s tags is
required. No object data is downloaded.

**Object Lock Status…** shows the retention mode and date, legal hold, and
event hold reported for a checked numbered version in Amazon S3. When AWS
supplies a lifecycle expiry or replication state, those details appear in
the report and the selected file's footer shows the most relevant one. The
check reads metadata only.

In Development, a manual Amazon S3 connection can enable **Save New Version in
Amazon S3…** for an eligible connected text draft of up to 64 KiB. The bucket
must stay private and versioned, and the original folder must remain open.
Amazon S3 checks the current content validator before accepting the upload.
Traverse verifies both numbered versions afterward. If the save is unconfirmed,
use **S3 Save Activity** to check the current version or recover the local backup.

For Amazon S3 in local Preview, choose **Allow new AWS S3 objects** and enter
the bucket owner's AWS account ID to enable checked uploads to the chosen
prefix. Upload, Paste a Copy, and drops of local files into the listing can
review one file up to 64 MiB or up to eight files of 1 byte to 4 MiB each.
For a single file over 16 MiB, Traverse streams a private local copy, shows
byte progress, and checks the checksum Amazon S3 reports for the entire
object. **S3 Activity** checks a recorded key after an interrupted request.
Each upload uses an unused object key and keeps the local original. **Duplicate…**
copies the data of one eligible object to an unused name in the same prefix.
With two folders inside the same checked Amazon S3 connection, **Copy to Amazon
S3 Pane…** creates one new object in the other folder. For either action,
objects over 4 MiB and up to 512 MiB require an exact version ID and full-object
SHA-256. Traverse verifies those copies without downloading either object.
The original key and its version history stay in place. The copy uses the
destination prefix’s access rules. **Copy Earlier S3 Version…** copies an
eligible earlier version.
Under **File → New**, use
**New Folder** to create an S3 folder marker at an unused prefix, or **New Text
File** to create an empty `.txt` object. **Upload Folder to Amazon S3…** creates
a new prefix from one local folder. Choose an empty folder or one with a single
level of up to eight files of 1 byte to 4 MiB each. Completed uploads stay
available if the group stops. Review unconfirmed requests
in **S3 Activity** before trying the name again. The Hetzner Object Storage
profile in this form is read-only.

In a Development Scaleway connection, choose the project and a bucket with
versioning enabled. Allow creating new objects to use **New File…** or upload
one local file of 1 byte to 16 MiB to an unused key. You can also upload
up to eight files of 1 byte to 4 MiB each with one review, including through
**Copy to Other Pane** from a local folder. Each completed upload stays
available if the group stops. Use **Scaleway Upload Activity** to check an
unconfirmed upload before trying its name again. **Duplicate…** copies a
checked current object to an unused key. **Edit a Local Copy…** opens eligible text, and **Publish
to Scaleway…** saves the draft under a new name. You can remember the selected
project and its creation permission. **Version History…** shows numbered
Standard versions that Traverse can check. For earlier objects within the
size limit, open a text comparison, save a checked local copy, or use
**Copy Earlier Version in Scaleway…** to create a separate object up to 4 MiB.

In a Development DigitalOcean Spaces or Wasabi connection, **Version History…**
shows earlier numbered versions of a checked object in a version-enabled bucket.
You can open or compare eligible text and save a local copy of a checked
Standard version up to 16 MiB. Opening an editable local draft keeps changes
on this Mac.

Enter the bucket’s region for the service you choose. For a session-only
connection, Traverse keeps access keys until you disconnect. Paste an
`s3://bucket/folder/` address in the
Bucket field to fill Bucket and Folder Prefix. **Go → Copy S3 Folder
Address** copies the current folder in the same format. The service and
signing region come from the connection form.
Use **Copy S3 Object Address** on a selected file to copy its exact bucket
and encoded key. Use the address with a client configured for that S3 service.
Choose **Go → Find by Name in Amazon S3…** to find object names across the
current prefix. The query stays on this Mac. Traverse reads up to five pages
of object listings and labels a partial search. Use **Show in Folder** to
recheck and select the same object in a fresh listing. **Show in Folder in
New Tab** leaves the original search open. **Copy S3 Object Address** is also
available on a selected search result.
Use **Open Folder in New Tab** on an S3 folder to browse the same bucket in
an independent tab without changing the original listing.
Drag an eligible S3 folder into an open local pane to review a new local
copy. Local Undo removes the completed copy.
With Amazon S3 uploads enabled, drag one eligible local folder into its
open pane to review the folder name and files before uploading.
**Download from S3…** and **Download Version…** can save one eligible
Amazon S3 object up to 64 MiB. The footer shows download progress. Traverse
checks the selected version and verifies the received bytes before creating
the local copy.
For an Amazon S3 Glacier Flexible Retrieval or Deep Archive object,
**Check Archive Availability** shows the restore state in the footer.
After Amazon S3 has restored the object, **Download Restored Copy…** checks
its expiry and version again before fetching data. In Preview, initiate
the restore in Amazon S3.

In Development, opt into **Allow reviewed AWS S3 archive restores** in the
connection’s Extra page after entering the bucket owner. **Request Restore…**
then reviews one eligible versioned archive. Standard retrieval may take several
hours, and AWS may charge for the request, retrieval, and one day of temporary
storage. **Archive Activity…** checks the recorded version after reconnecting,
including when the initial request could not be confirmed. The same access key,
bucket owner and allowed prefix can check a record in a read-only connection.

For a supported text object, **Edit a Local Copy…** creates a draft in
Traverse. Compare it with the checked original while the same S3 folder is
open. When uploads are enabled for Amazon S3, **Publish to Amazon S3…**
creates another object in that prefix. **Save** updates the local draft.

In Seafile, allow new libraries, folders and files when signing in. In the
library list, **File → New Seafile Library…** creates an empty library using
the server’s regular settings. In an eligible library root you can create
an empty file or folder and upload a checked local copy. Select **Allow
library renames for this session** while connecting to enable **Rename
Seafile Library…** for a selected writable library you own. Traverse checks
the library’s ID, name and contents revision before submitting the name
change. **Seafile Activity** shows unconfirmed creation, rename and upload
requests. Reconnecting requires a fresh choice for library renames.

In local Preview, use **Open Cloud Folder…** to choose a writable iCloud Drive
folder. You can create an empty folder or text file, rename an eligible
resident file, or copy local files. A single copy supports UTF-8 text up to
1 MiB and PDF and supported images up to 16 MiB. Choose or paste up to four
supported local files for one review when each file is 1 MiB or smaller.
Traverse creates the new files in order and keeps completed copies if a later
file cannot be created. For a larger single copy, the footer shows bytes
prepared on this Mac before the final copy check. Activity Review and Check Sync
show the result on this Mac. macOS manages iCloud sync.
With a chosen iCloud folder open in another pane, **Copy to Other Pane…**
offers the same new-file review for eligible selections from an ordinary local
folder.
Drop one eligible local file onto a directly listed available subfolder to review
the new copy there while keeping the current iCloud folder open.

From Preview in that folder, **Edit a Local Copy…** opens an independent
draft. Keep the original folder open in Traverse to compare with the selected
resident original or **Publish to iCloud…** using an unused name in that
folder. Ordinary **Save** updates your local draft.

Traverse Development offers these connections and the additional actions below.

After an interrupted folder copy, reopen the chosen iCloud folder and use
**Review iCloud Copies…** to check the saved progress. Traverse compares
the recorded files with their current copies on this Mac. A separate
individual review remains available for an unconfirmed file.

In Development, **Duplicate…** makes a new copy of one downloaded UTF-8 file
up to 64 KiB in a checked iCloud folder. Choose an unused sibling name with
the same extension. The original stays in place. macOS may fetch the source
if it is evicted before the coordinated read, and manages sync after creation.
Use **Review iCloud Copies…** if Traverse could not verify the new file.

For one available iCloud file in Development, **Properties → Remove
Download…** asks macOS to free this Mac’s local copy when it reports complete
sync and no pending transfer or conflict. The file stays in iCloud. Use
**Check Availability** to see whether the local download was removed.

In Development, drag one eligible downloaded iCloud file into another pane
showing a different folder from the same chosen iCloud root. Traverse opens
the existing Move review. You can also use **Move iCloud File to Other Pane…**.
Both routes check the source and destination before moving the file on this
Mac. Use **Review iCloud Moves…** to check a move that needs attention.

| Connection | What you can do in a supported folder |
| --- | --- |
| iCloud Drive and Mac sync drives | Browse a whole selected drive, or choose a custom sync folder. Check availability and use iCloud actions where macOS reports support. |
| Google Drive | Browse My Drive and supported Shared Drives, open or copy files, and use the create, upload, and file actions offered in the current tab. Requires Traverse’s configured Google sign-in. |
| Dropbox App Folder | Browse Traverse’s app folder, open earlier versions, and download files. With file changes enabled, use the offered upload, rename, Trash, and draft-save actions. Rename works on eligible files and confirmed-empty folders in the root and checked subfolders. At the App Folder root, Upload Folder accepts an empty folder or up to eight local files of at most 4 MiB each. If an upload stops, already completed files stay in the new folder. Requires a configured Dropbox connection. |
| Personal Dropbox | A separately configured Development connection browses the personal Dropbox home, shows earlier versions, and downloads eligible files. Choose whether Traverse may add top-level folders or new files. File creation adds an empty text file or one local file up to 4 MiB in the home or a checked personal folder. Shared or incomplete folders are excluded. Existing top-level-only sign-ins keep that scope. |
| OneDrive Personal | Browse a personal Microsoft drive, compare earlier versions, and download files. **Copy Earlier OneDrive Version…** saves a supported version as a new file in a writable folder. With file changes enabled, upload one eligible local file up to 64 MiB or up to eight files of 4 MiB each. Rename an eligible file or unshared folder in its current parent. Upload Folder accepts an empty folder or up to eight nonempty local files of at most 4 MiB each. OneDrive Activity can check an unconfirmed operation after a stop. Requires a configured OneDrive connection. |
| Nextcloud and classic ownCloud Server | Browse your server files and direct incoming shares, find names, use Favorites, create supported folders, and save checked local copies. Version History can compare or download an earlier file. Trash shows deleted items. |
| Pydio Cells | Browse workspaces or open one workspace directly with its HTTPS `/dav/workspace-name/` link. Use a personal access token for the session and save checked local copies. |
| OpenCloud and ownCloud Infinite Scale | Browse your Personal space and save local copies of supported files, folders, and earlier file versions. |
| Seafile | Browse your libraries and view earlier versions or recent deleted items. With file changes enabled, upload new copies or create supported folders and empty text files. |
| S3-compatible storage | Browse and download from the bucket and prefix you choose. Eligible Amazon S3 connections can opt in to creating new objects. |
| pCloud, Koofr, Hetzner Storage Box, Infomaniak kDrive, Fastmail Files and Synology NAS | Browse and download using the selected service’s connection form. |
| Custom WebDAV | Browse and download. In Development, a checked starting collection can opt in to new folders, new files, single-file uploads and separate editor copies. |

When **Upload Folder** is available in a Dropbox App Folder, Seafile library,
Nextcloud folder, or supported ownCloud Server folder, you can also drag one
eligible local folder into that pane to open the same review.
When you open **Version History…** for supported WebDAV, Seafile, and Amazon
S3 files, the footer keeps the number of earlier versions shown and indicates
when the report is partial. Changing the selection clears the count.

In an open OneDrive Personal folder, select a file or folder and choose
**Open in OneDrive** to open its checked direct address in your browser.
**Copy OneDrive Link** copies the checked address for people who already have
access. It leaves sharing settings as they are.
**Check Storage** shows the Microsoft account quota, remaining space and, when
reported, capacity warnings and Recycle Bin usage.
**Media Details…** shows details OneDrive reports for the selected image,
video or audio file, such as dimensions, duration, frame rate or capture date.
It is available from the footer and the file menu. Traverse reads metadata
without downloading the file.
With file changes enabled, drop one available local file up to 4 MiB onto a
folder row in an unfiltered listing to review a new upload into that folder.
The tab stays where it is. Traverse checks the folder again before sending the
file and refuses an occupied name.
**Go → OneDrive Folders** opens an existing Documents, Photos, Camera Roll
or Music folder in Traverse using its OneDrive identity. The folder can be
renamed or moved within the same personal drive.
With file changes enabled, **New File…** creates an empty file in the current
folder. Enter the full name with any extension you need. Traverse checks that
the name is vacant and reads back the new file. If the result is interrupted,
check **OneDrive Activity** before using the same name again.
An extensionless file opens as plain text in Traverse. When the editor
recognizes the language, **Save As…** and supported new-copy dialogs can
suggest an extension. The proposed name remains editable.
With file changes enabled, **Move to OneDrive Recycle Bin…** also accepts a
checked unshared folder. The folder and its contents move together. Use
OneDrive Activity to check an interrupted request and OneDrive’s Recycle Bin
to restore a recycled item.
An eligible image or PDF over 16 MiB and up to 64 MiB can use **Preview
Thumbnail**. It displays the provider's rendition in the read-only preview
window and keeps the full file download as a separate action.
The action uses the address Microsoft reports for that item. Address shapes
that Traverse cannot verify stay inside the current tab.
Choose **File → Check Sharing…** to view the reported read, edit, and inherited
permission counts across up to four checked pages visible to your account.
The report also shows expiration dates and password protection when OneDrive
reports them. The footer displays the earliest reported expiry for the
checked selection. Partial reports are marked.

When direct access is configured, choose **Connect Google Drive** and approve
access in your browser. Give the connection an optional name and select
**Keep me signed in on this Mac** to reopen it from **Locations** or
**This Mac → Network Storage** using Keychain. Closing the tab keeps the
shortcut. Leave the checkbox clear for a session-only connection. Choose
**Add Google Account…** to connect another account, or use **Manage
Connection** on a saved shortcut to rename it, switch accounts, or forget its
sign-in on this Mac.

The footer shows the account name or email and the storage information Google reports.
Use **Check Storage** in the Google Drive actions to refresh it. Open connection
details for separately reported Drive and Drive Trash usage. For Google Drive,
OneDrive and Dropbox, the last explicit account check follows navigation in
the same tab. Workspace
accounts with pooled storage may report organization-wide total usage.
Select eligible files and choose **Copy to Local Pane…** from the File menu
to download checked copies into an open ordinary local folder.
In My Drive, **Download…** and **Copy to Local Pane…** handle one checked
stored file up to 256 MiB. Files over 16 MiB use private staging with
byte progress.
With two different Google accounts open in separate My Drive panes, select one
eligible stored file up to 4 MiB and choose **Copy to Other Drive Pane…**, or
drag it into the receiving pane. Review the account, folder and new name. The
copy uses the receiving folder’s sharing settings.
In **Version History…**, use **Download Version…** to save an earlier stored
file version marked **Keep Forever** in Google Drive. Traverse checks the
version and Google's checksum before saving a separate local file. The limit
is 256 MiB in My Drive and 16 MiB in Shared Drives.
For a private stored My Drive file you own, **Copy Earlier Google Drive
Version…** creates a separate file from a checked Keep Forever revision of
up to 4 MiB. The copy inherits the folder’s sharing settings. Use Drive
Activity to check a copy Traverse couldn’t confirm.
For an eligible earlier revision of a private file you own in My Drive,
**Keep Forever…** asks Google Drive to preserve that revision. Google counts
it toward storage. Reopen Version History to check an unconfirmed result.

For Google Docs, Sheets and Slides with revision access, **Version History…**
shows the dates and publishing status Google reports in My Drive and Shared
Drives. The footer shows how many versions the check displayed. The Google
editor may have a longer history.
Choose **Comments…** on a Google Doc, Sheet or Slide in My Drive or a
Shared Drive to read the first page of reported top-level comments.
Traverse shows plain text, author, date and open or resolved status when
Google supplies them. The footer follows the selected document. Open the
document in Google Drive for replies, anchors and the rest of the discussion.
From a selected item in a regular My Drive or Shared Drive folder, use
**Sharing Details…** to see the roles and access reported by Google. Traverse
shows reported link or search access, expiration, and inherited grants where
available. Open the item in Google Drive to manage its sharing or see entries
beyond the first reported page.
When Google reports that you can share the item, **Access Requests…** in
that report checks the first page of pending requests. The footer shows the
count for the selected item. Respond to a request in Google Drive.

When a file is selected, the footer offers **Version History…** if Google
allows it. The footer and Properties show reported content locks and Drive
storage, which can include earlier versions kept forever.
For an eligible folder you own in My Drive, **Folder Color…** offers the
palette Google Drive reports for the account. The browser displays the
reported color on the folder icon and in Properties. Applying a color
checks the selected folder again and changes just its Drive color.
Drag one available local file up to 4 MiB or one eligible local folder onto
a folder row in My Drive to review an upload there. Traverse checks the selected
folder and the new name. The current tab stays open at the same location.
In an eligible My Drive tab, **Upload Folder…** previews the names in a
local folder before creating it. It accepts up to four files of 4 MiB each and
four subfolders across two levels. Shared Drive folder uploads are flat.
If a folder upload stops partway through, Traverse reports how many items it
verified. Use **Review Drive Activity** to check an unconfirmed result.
In My Drive, select an unshared folder you own and choose **Duplicate…** to
create a separate sibling with a new name. The folder can be empty or contain
up to eight checked files without subfolders. Each file can be up to 4 MiB,
with up to 16 MiB in total. The copy inherits the parent’s sharing settings.
With two My Drive panes open side by side, choose **Copy to Other Drive
Pane…** or drag the selected folder into the receiving pane. Traverse
reviews the receiving folder, name and file count before copying. With two
different accounts, the review also identifies both accounts. The copy
uses the receiving account’s folder sharing settings and keeps the source.
If the copy stops partway through, the verified items stay in place and any
unconfirmed item is available in **Review Drive Activity**.
In **Starred in Google Drive**, choose **Remove Star** from the
selected item's context menu. Traverse checks the change with Google before
refreshing that tab.
From **Starred in Google Drive** or **Recently Viewed in Google Drive**, use
**Show in My Drive** to find an item you own. Traverse checks its current
location and selects the item in a new folder tab filtered by its name.
Clear the name filter to see the whole folder.
In an eligible Drive folder, choose **Export Word Copy…**, **Export Excel
Copy…**, or **Export PowerPoint Copy…** from a Google Docs, Sheets, or Slides
file's context menu. Choose an unused name in a local folder. Traverse saves
the provider's Office export as a separate file. The Drive original stays
in place.
**Shared with Me in Google Drive** shows the date each listed item was shared
with your account. Properties also shows when that file was last modified.
In a Shared Drive folder, **Only Starred Items** filters the current folder by
your stars. Paging and name search keep the filter. Turn it off to make
folder changes.
With two folders from the same Shared Drive open side by side, select a
supported file and choose **Copy to Other Drive Pane…** or drag the file into
the receiving pane. The copy inherits that folder’s sharing settings.
**Review Drive Activity** in the receiving folder can check an uncertain
result.
In My Drive, **Move Folder to Other Drive Pane…** moves an eligible private
folder with up to eight private stored files to a second pane in the same
account. Subfolders, shortcuts and Trash entries are ineligible. Traverse
checks the folder and its reported contents and looks for an occupied name.
Google Drive applies the receiving folder’s sharing settings to the moved
items. The folder keeps its Drive ID. Use **Review Drive Activity** to check its
current location if the move needs review.
In My Drive, **Move to Google Drive Trash…** can move an eligible owned,
unshared folder with its contents. **Trash in Google Drive** can restore
that folder to its checked original location when its name is available.
Use **Review Drive Activity** to check an unconfirmed move or restore.
From a Shared Drive’s root, **Go → Trash in This Shared Drive…** shows its
reported Trash entries and dates. The sheet labels a partial list and leaves
the current tab in place. Inside a Shared Drive subfolder, **Go → Trash in
This Folder…** shows items that were direct children of that folder. For an
eligible file whose recorded parent is the open folder, **Review Restore…**
checks Google’s permission, the file’s revision and whether its name is free.
If Google’s result is uncertain, **Review Drive Activity** in the original
folder checks where that exact file is now. Use Google Drive for other Trash entries.

In a connected Dropbox or OneDrive folder, choose **Open Folder in New Tab**
for a listed subfolder. The new tab uses the current sign-in and has its own
navigation. **Disconnect This Tab** stops just that tab's connection.
Dropbox can download one checked file up to 64 MiB with **Download…** or
**Copy to Local Pane…**. Larger files use private staging with byte progress.
Traverse checks the selected revision and Dropbox content hash before saving
the local copy. **Version History…** applies the same checks and size limit
when saving an earlier version.
With changes enabled for the Dropbox App Folder, **Upload File…** accepts
one local file up to 64 MiB. A file above 4 MiB uses private staging and
shows byte progress. Traverse checks the new name and Dropbox content hash.
Drop one local file of up to 4 MiB onto an eligible unshared folder row to
review a new copy in that folder while keeping the current tab open. The same
row action is available in Personal Dropbox when folder uploads are enabled.
A group still accepts up to eight files of at most 4 MiB each.
The same two single-file actions in OneDrive Personal can save a checked
file up to 256 MiB, with private staging and progress for larger files. The
selected item and content tags and the checksums that OneDrive supplies
must still match before the local copy is saved.
**Version History…** can also save an earlier OneDrive version up to 256 MiB.
Traverse checks the selected version's ID and size before and after the
transfer. OneDrive's version metadata does not include a content checksum.
In Development, **Copy Earlier Version to OneDrive Pane…** creates a named
copy of an eligible version up to 4 MiB in a second writable pane connected
to the same OneDrive. Use **OneDrive Activity** to check an unconfirmed copy.
With changes enabled, **Restore Earlier Version…** makes a checked earlier
version current for an eligible unshared file. Both versions must be from
1 byte through 4 MiB. Traverse checks the new current bytes and verifies that
the version from before the restore is still available. Use **OneDrive
Activity** to check an unconfirmed restore.

**Publish New OneDrive Copy** also accepts an empty local draft. The name
must be unused, and the original remains available.

In Development, **Replace OneDrive File…** is available for a checked
nonempty text draft up to 64 KiB with changes enabled. Traverse verifies a
separate edited copy, checks that the original reached the OneDrive
Recycle Bin, then creates a new file at the original name. The local
draft and separate edited copy stay available. Use **OneDrive Activity**
to check a replacement that could not be confirmed. If the original reached
the Recycle Bin and the final upload is still unused, **Finish Publishing**
rechecks the edited copy and publishes it under the original name. Choose
**Save Edited Copy Locally…** to keep a copy on this Mac while the replacement
record stays available. When OneDrive reports
that the file is checked out, check it in before replacing it.

In S3 storage, select up to eight eligible objects and choose **Download
Selected Files…** or **Copy to Local Pane…**. Traverse shows progress in the
footer and keeps independent local Undo for each completed copy. The selected
files may total up to 64 MiB. In Amazon S3, a selected file larger than
16 MiB needs private local staging.

With uploads enabled, **Publish New Copy** from an Amazon S3 or Cloudflare
R2 draft can create an empty text file at an unused name. The original
remains available. Use the provider's **Activity** view to check an
unconfirmed copy.

In Amazon S3 **Deleted Objects…**, **Download a Copy…** can save a checked
earlier version of up to 64 MiB. Versions above 16 MiB need private staging and
show download progress. **Save a New S3 Copy…** saves a checked
earlier version of 1 byte to 4 MiB under a different name in the current
prefix. This requires uploads to be enabled and a complete deleted-object
list. The original key stays deleted. Use **S3 Activity** if Traverse cannot
verify the new copy.

For Cloudflare R2, **Save this read-only connection in Keychain** in Extra
keeps a separate named shortcut for the checked bucket and prefix. Use the
account’s S3 API endpoint and a bucket-scoped **Object Read only** key without
a session token. The shortcut opens from Locations or This Mac.

In Development builds, allow new files when connecting to a Cloudflare R2
prefix. **New Folder…** creates a checked zero-byte placeholder that appears
as an empty folder. **New File** creates an empty object. **Upload to
Cloudflare R2…** accepts one nonempty local file up to 16 MiB or up to eight
nonempty files of 4 MiB each.
You can also paste, drop, or copy those files from another local pane into
the prefix. Each gesture opens the same upload review.
Traverse reviews the names before starting and checks each new object.
An interruption leaves verified objects available and stops the remaining uploads.
**Duplicate…** copies the data of one checked, nonempty object up to 16 MiB
into the current prefix. An editable local text draft can also **Publish to
Cloudflare R2…** as a new object up to 64 KiB. These actions require a vacant
name. The new object uses the bucket’s access rules. Use **S3 Activity…**
to check a copy the app could not confirm. Cloudflare R2 in Preview supports
browsing and downloads.

In Development, enable **Allow edits to existing R2 text files** when
connecting to a prefix with a write key. **Save Changes to Cloudflare R2…**
in a local draft checks the original object before submitting the edit. R2
accepts the save only while its content validator matches. This supports plain
UTF-8 objects up to 64 KiB in the Standard storage class. **R2 Original Save
Activity…** checks the current object independently and lets you save a copy
of the previous text on this Mac. Once Traverse verifies the save and stores
its backup, you can continue editing in the same window. Activity keeps each
previous text available until you clear its local backup. If the backup store
is unavailable or full, resolve it in Activity before another save. The edit
permission lasts for this connection.

For a Nextcloud installation, enter its HTTPS address and approve the
connection in your browser. You can also paste a Nextcloud Files link or your
account's WebDAV address. Traverse fills the installation address and starts
sign-in there. Choose **Use App Password…** if your installation
requires a manually issued app password. Use the username and app password from
your Nextcloud account’s Personal Settings → Security page. Pending Google
Drive, Nextcloud, and OpenCloud sign-ins offer **Open Browser Again** to return
to the same approval. OpenCloud and ownCloud Infinite Scale accept a copied
Space WebDAV link in the Server Address field. The link fills the installation
address. After sign-in, open Project Spaces to switch from your Personal space.
In an
ordinary Nextcloud folder, use **Go → Open This Folder in Nextcloud** or
**Copy This Folder’s Nextcloud Link**. The link uses the recipient’s existing
Nextcloud access. In Nextcloud name or tag search, **Show in Folder in New
Tab** checks the selected file in its actual folder and keeps the search open.
For an eligible file on classic ownCloud Server, **Version History…** opens
earlier versions reported by your server. Compare an earlier text version or
download a checked copy of up to 16 MiB. Local Undo removes the downloaded copy.
When server writes are enabled, **Copy Earlier Version in ownCloud Server…**
saves an eligible earlier version of up to 4 MiB under an unused name in the
same unshared folder. The current file and its version history stay in place.
Choose **Open as an editable local draft** in that folder to edit an eligible
text version on your Mac. The draft can compare against the current file and
publish to an unused name. Ordinary Save updates the local draft.
Use **Copy Activity…** if Traverse cannot confirm the new file.
Use **Go → ownCloud Server Trash** to view deleted names, original locations,
and deletion dates. On an eligible file, **Open Former Folder in New Tab**
checks its reported location and opens the current folder for read-only
browsing while the file stays in Trash.
When server writes are enabled, **Restore to Original
Location…** returns one eligible file to its former unshared folder. A file
already using the name stays in place. With checked Development writes,
**Restore With a Different Name…** offers an unused name in the same former
folder. **Restore Activity…** checks pending restores from Trash or the
account’s top-level folder.
At the ownCloud Server root, **Go → Find by Name in ownCloud Server…**
shows a read-only list of checked filename and folder-name matches. Open a
result to navigate to its current folder. The server can also search indexed
content, depending on its configuration. Traverse displays matching names
and reads file bodies only after a separate file action.
**Go → Shared with Me in ownCloud Server…** lists accepted direct shares
from users on that server. **Open Read-Only Tab** checks the share and its
mounted item again before opening the folder or revealing the selected file.
The list keeps share approvals and permissions in the server’s own interface.
In a local signed Preview, **New Folder…** can create an empty folder in an
identified, unshared classic ownCloud directory with creation permission.
Traverse checks the new folder against the identity returned by the server.
An unconfirmed request appears in **Folder Activity**.
**File → Upload File to ownCloud Server…** sends one nonempty local file of up
to 64 MiB into an eligible folder using an unused name. Files above 4 MiB need
private local staging. The footer shows accepted upload bytes before Traverse
checks the assembled file. The server stages the upload before publishing.
Traverse checks the returned file identity, length, and data digest.
Use **Copy Activity…** to check an upload that could not be confirmed.
**File → New File…** uses the same checked publication to create an empty file
under the name you enter.
**File → Upload Folder to ownCloud Server…** creates a separate folder with
up to eight local files of up to 4 MiB each and four subfolders across two
levels. Traverse checks each newly created folder before uploading into it.
Verified items stay in the new folder if the upload stops. Use **Folder
Activity…** to check an unconfirmed folder or **Copy Activity…** to find an
unconfirmed file. Check the file from its destination folder or a checked
ancestor on the same account.
Use **Rename…** on one eligible file in its existing unshared folder.
Traverse checks the selected version, chooses an unused sibling name, and
verifies the file’s identity at the new location. **File Change Activity…**
checks an unconfirmed rename.
Use **Duplicate…** on an eligible file up to 4 MiB. Traverse checks the selected
version and verifies the bytes of the separate copy in the same folder. The
original stays in place. **Copy Activity…** checks pending local records.
With a different folder from the same classic ownCloud account open in
another pane, **Copy to ownCloud Server Pane…** copies one checked file up
to 4 MiB. Use an unused name in the receiving folder. If the server’s reply
is inconclusive, check the pending name in **Copy Activity** there.
**Move to ownCloud Server Pane…** moves one eligible file under its current
name between two checked, unshared folders on the same account. The server
must report move permission and an unused destination name. Use **File
Change Activity…** to check an unconfirmed move from either folder.
In a checked Seafile library, **Download…** can save one selected file up
to 64 MiB. Larger files use private staging and show byte progress. Traverse
checks the version again before publishing the local copy. **Copy to Local
Pane…** offers the same transfer to a checked local destination.
At the Seafile library list, **Get Info** reads the server’s current access,
size, and file count for the selected library when those details are available.
In **Version History…**, download a checked earlier version up to 64 MiB.
Larger versions show progress and use the same private staging. Traverse
checks that the same version remains in the server's history before saving
the local copy.

In a checked Seafile library, **Go → Starred in This Library…** lists the
available starred files and folders in that library. **Show in Folder**
checks the entry again, opens its containing folder, and selects it.
In Development, **Change Seafile Star…** changes the personal star on one
selected file in a writable folder. Traverse checks the file and current
star before sending the change, then checks the starred list again.

From the top level of an owned Seafile library, **Go → Library History…**
shows up to 25 recent updates with dates and any snapshot labels reported
by Seafile. The sheet also indicates when older updates are available.

In a Seafile library,
**Go → Library Trash…** shows the provider’s recent deleted names and original
folders alongside their deletion dates. **Open Former Folder** checks the
recorded location and opens its current contents in a new tab. Select a checked deleted file or folder
and choose **Download a Copy…** to save that version on this Mac. A folder copy
can include up to 16 files, eight subfolders, and 16 MiB of data.
The entry stays in Seafile Trash. Local Undo removes the downloaded copy.
**Compare with Current…** opens a read-only comparison with the file now at the
deleted item’s recorded location. Both files must be supported text up to 64 KiB.
In a writable Seafile folder, **Copy to This Folder…** creates a new file
from an eligible deleted file of up to 4 MiB. Traverse checks the stored
revision and the new name. The new copy uses the current folder’s access.
If Seafile cannot confirm the upload, check **Seafile Activity** before
trying the name again.

Use **Download Folder…** on a supported Nextcloud, classic ownCloud Server,
OpenCloud Personal, or ownCloud Infinite Scale Personal folder to save a new local copy. These connections
support up to 64 MiB across the folder's checked files. The transfer checks
the folder tree, keeps empty subfolders, and shows progress in the footer.
Drag an eligible file or folder into an open local pane to copy it. Folder
copies open a review first. Local Undo removes the completed copy.
Select up to eight files in those folders and use **Download Selected Files…**
or **Copy to Local Pane…** for up to 64 MiB in total. A file larger than
16 MiB needs private local staging. If a later download stops, completed
copies keep their own local Undo.
In OpenCloud Personal, **Version History → Download Version…** can save an
earlier version up to 64 MiB when the server reports a strong version tag
and Traverse can prepare private local staging.

From a local folder, **Copy to Other Pane** can also start the existing
upload review in an open writable Nextcloud, Amazon S3, Dropbox, OneDrive
Personal, or Seafile folder. Select up to eight eligible local files. The
receiving connection’s size and name rules apply, and the local originals
stay in place.

For a single file larger than 4 MiB, OneDrive shows upload progress and
checks the new file’s bytes before reporting success. If a transfer stops,
check the result in **OneDrive Activity** before trying the same name again.

In a writable Seafile folder, select a file and choose **Copy Earlier Seafile
Version…** to save a revision of up to 4 MiB under a new name in the same
folder. The copy uses the folder’s access rules. Open **Seafile Activity**
to check an unconfirmed copy before trying the name again.
**Copy Earlier Version to Seafile Pane…** sends a checked revision up to
4 MiB to a different writable Seafile pane in the same signed-in account.
Choose a new name before copying. The original revision stays in place.
**Copy Earlier Dropbox Version…** offers the same new-name workflow for a
checked file in a writable Dropbox App Folder. Use **Dropbox Activity** to
check a copy that could not be confirmed.
For an eligible stored file up to 4 MiB, **Restore Earlier Dropbox Version…**
can make a checked earlier version current in the same Dropbox App Folder
file. Dropbox checks the selected current revision before writing. Use
**Dropbox Activity** to check an unconfirmed restore. Select the file to open
**Version History…** from the footer.
When Dropbox reports a lock on a selected file, the footer shows who holds
it relative to the connected account. **Properties** includes the reported
holder and date when available.
On a checked Dropbox file, **Sharing Status…** shows whether Dropbox lists
direct members and whether its containing shared folder is read-only.
Properties and the footer show available facts for the selected file.
In **Dropbox Deleted Entries**, **Save a New Dropbox Copy** writes an eligible
earlier version of a removed file under a different name in the writable App
Folder. The old name stays removed. Versions up to 4 MiB can be copied in
Dropbox. The separate local download remains available for eligible versions.

In a configured OneDrive tab, select one eligible file up to 4 MiB. If another
pane is open to a writable Nextcloud folder, **Copy to Nextcloud Pane…**
creates a new file there and keeps the OneDrive original.
From My Drive, use **Copy to Nextcloud Pane…** or drop one eligible stored
file up to 16 MiB onto a writable Nextcloud pane. Google Docs, Sheets and Slides
have separate Office export actions for copies up to 4 MiB. Each copy uses an
unused name and keeps the Google original. **Copy Activity** can check a copy
that Traverse could not confirm.
In a configured My Drive tab, **Copy Folder to Nextcloud Pane…** copies an
unshared folder you own into a separate writable Nextcloud pane. It accepts
up to eight unshared stored files of 4 MiB each and 16 MiB total. The folder
can be empty. Subfolders, shortcuts and Google Workspace documents require
their own actions. Use **Copy Activity** to check an unconfirmed child.
In the other direction, **Copy Folder to Google Drive Pane…** copies an
unshared Nextcloud folder into an open writable My Drive pane with the same
flat-folder limits. Review its files, new name and destination sharing before
copying. Drive Activity verifies any unconfirmed file in the new folder.
With a writable OneDrive pane open, **Copy to OneDrive Pane…** copies one
unshared stored My Drive file you own, up to 4 MiB. **Copy Folder to OneDrive
Pane…** copies an unshared folder you own, with up to four direct subfolders
(including empty ones), eight nonempty files of 4 MiB each and 16 MiB total.
Review where the files and folders will appear before the copy. Traverse keeps
the originals and the verified OneDrive items if the transfer stops. Use
**OneDrive Activity** to check an unconfirmed item at its exact path. Drag
the eligible item to the background of the receiving OneDrive file list to
open the same review. Drop one eligible file
on a writable folder row to copy directly into it without opening the folder.
From OneDrive, **Copy to Google Drive Pane…** or **Copy Folder to Google Drive
Pane…** uses the same kind of review for a separate writable My Drive pane.
Select one checked private file up to 4 MiB, or a folder with up to four direct
subfolders and eight checked files within the same limits. Drag to the
receiving pane’s background to review the checked copy, or drop one file
directly onto a writable folder row. Check unconfirmed copies in **Drive Activity**.
You can also copy one eligible Nextcloud file of up to 4 MiB to a second
pane with uploads enabled for Amazon S3. From an Amazon S3 pane, **Copy to
Nextcloud Pane…** saves the data of a checked current object of up to 16 MiB
in a new file and keeps the S3 original. With private local staging, the
Amazon S3 to Nextcloud copy supports objects up to 64 MiB. The receiving
pane shows progress as Traverse reads, uploads, and verifies the new copy.

Between a configured Dropbox App Folder and a writable Nextcloud folder, use
**Copy to Dropbox Pane…** for an eligible unshared Nextcloud file up to 4 MiB.
**Copy to Nextcloud Pane…** accepts an eligible unshared Dropbox file up to
16 MiB. Review the receiving location and choose a vacant filename. The new
file uses the receiving folder’s access rules.
Choose **Copy Folder to Dropbox Pane…** to copy an unshared Nextcloud
folder into the writable Dropbox App Folder. Traverse checks up to eight
files of at most 4 MiB each, with a 16 MiB total and no subfolders. The
original remains in Nextcloud. Open **Dropbox Activity** to review an
unconfirmed file in a partially copied folder.
From the root of the writable Dropbox App Folder, **Duplicate Folder…**
copies an eligible unshared folder beside the original. The same file limits
apply, including the option to copy an empty folder. If a copy stops, the new
folder keeps completed files. Check any uncertain file in **Dropbox Activity**.

For two folders in the same Nextcloud account, **Copy to Nextcloud Pane…**
can copy one eligible unshared file of up to 64 MiB into a different writable
folder. Choose a vacant name for the new file. The original stays in place.
If the server response leaves the result uncertain, use **Copy Activity** in
the receiving folder to check the recorded name.

**Copy Folder to Nextcloud Pane…** creates a new folder in a writable pane on
the same account. It copies one level of up to four subfolders, including
empty folders, and up to eight checked files across the tree. Each file can
be up to 4 MiB, with 16 MiB total. The original stays in its pane. Completed
items remain in the new folder if the copy stops. Use **Folder Activity** or
**Copy Activity** to review unconfirmed requests.
Use **Duplicate Folder…** to make the same checked copy beside the original
in a writable Nextcloud folder. **Duplicate…** also works on one eligible
Nextcloud file of up to 16 MiB.

In two separate Seafile panes, **Copy to Seafile Pane…** copies one checked
file of up to 4 MiB into a different writable library folder. The panes can
use different accounts. The name prompt identifies the receiving account and
server for a copy between accounts. Choose a vacant name. The destination
folder’s access governs the new copy, and the original stays in its folder.
For an unconfirmed request, open **Seafile Activity** in the receiving pane
to check the recorded name.
With two different libraries on the same Seafile account, **Copy Folder to
Seafile Pane…** copies a flat folder containing up to eight nonempty files,
at most 4 MiB each and 16 MiB total. Empty folders are supported. If the
server returns a different name after a collision, Traverse stops and shows
the unconfirmed request in Seafile Activity. Verified files stay in the
receiving library if a later file stops.

Click a column heading to sort the loaded rows in Google Drive, Dropbox,
OneDrive, Seafile, S3, or a WebDAV provider. The filter and your selection
stay in place. The footer shows the selected file’s size when the provider
reports it. Multiple selections show the selected count.
When all selected items are files and every size is reported, the footer
also shows their total. It uses the current listing.
In a checked Nextcloud, ownCloud, or OpenCloud folder, Refresh also keeps
selected rows whose provider identities still match.

### Keyboard and appearance

Choose **Explorer**, **Mac** or **Custom** in Settings. Explorer behavior includes
F2 Rename, F4 Address, F5 Refresh and Delete to Trash. Mac behavior keeps
familiar native choices; Custom lets you adjust the supported actions.
Control aliases cover browser tabs, navigation, file commands and file-list
selection. Command equivalents stay available, and text fields/editors keep
their own editing behavior. Space opens Quick Look in each preset.

Both presets use **F6 / Shift-F6** to move between the sidebar, address, search,
file list and available Preview controls, and **Control-Tab / Control-Shift-Tab** to change tabs. Use
**Shift-F10** for the focused selection's context menu. These actions also live
in Go → Keyboard Navigation and Window. On keyboards that use function keys
for hardware controls, hold Fn too. macOS shortcuts and active text composition
keep priority; Custom can change or disable Traverse's bindings.

Find a Command searches the current browser or editor's actual commands. You
can use the menu, context action or shortcut that suits the task.

Use **Search Settings** (`⌘F` in Settings) to find a specific control by name
or related words. Try `swap pane shortcut` to jump to that command's binding.
Choose a result with the mouse or press Return to jump to the highlighted row.
Click the X or press Escape to clear the search and return to the page list.

Use **Edit → Select by Name…** in a local folder or on the current ZIP or TAR
page. Enter part of a name, or use `*` for any text in a pattern such as `*.pdf`.
The command can replace, add to or remove from your selection. It matches the
names already displayed.

### Terminal and comparisons

**Open Terminal Here** opens the current local folder in Apple's Terminal,
including folders on mounted drives. A selected folder has the same action in
its context menu. The navigation button is on by default and can be hidden in
Settings → General or during setup. This opens a local shell; it does not start
an SSH session or extract an archive.

Select **two local files** and choose **Compare Files** to open an external diff.
Automatic chooses an installed supported app; General lets you prefer
Kaleidoscope, Beyond Compare, Visual Studio Code or FileMerge from the active
Xcode installation. Display order decides the left and right files. Traverse
passes each path separately without a shell command or an automatic merge.
The comparison app controls any editing you do there. Remote and archive members
need an explicit local copy first.

Use **File → Compare → Compare Text Files…** on two local text files to review
them in Traverse.
With one file selected in each pane, choose **Compare Text with Other Pane…**.
The focused pane's file appears first.
You can also select just one supported text file when the other pane lists a
file with the same name and has no selection. The divider offers **Compare
Text with Matching Filename** using the visual pane order. The File menu's
comparison command uses your focused pane first. Your selections stay put.
The diff opens both files read-only and counts added and removed lines. Use
**F7 / Command-F7** to step through the change groups. Refresh rereads the same
files. If another app replaces either file, select both files again to start a
new comparison.
**F6** switches text panes. Find and Go to Line follow the focused pane.
Enter a line number or a position such as `240:6` in Go to Line.
**Find in Diff** (`⇧⌘F`) searches changed lines or all lines on both sides of
the displayed snapshot. A short selection fills the search field. Choose a
result to select its exact text. Refresh retires old results and keeps the query.
Use `⌥⌘G` and `⇧⌥⌘G` to visit the next or previous result while reading
either pane. The same shortcuts work in Find Across Diffs.
Added lines have a green fill and a plus sign. Removed lines have a red fill
and a minus sign. The signs also distinguish the two sides in grayscale.
Paired changes can also highlight the exact text that changed within a line.
Use **View → Highlight Changes Within Lines** to toggle those marks in split
or unified view.
Very long lines and grouped overviews keep their line shading.
Use **View → Whitespace** to hide trailing spaces and tabs, or changes in
indentation and repeated spacing. The viewer keeps the original text, current
selection, Find and scroll position.
**Link Scrolling** follows matching lines across insertions and deletions. Turn
it off in the viewer or change the default in Editor Defaults. Large comparisons
that show a grouped overview use independent scrolling. The viewer accepts
UTF-8 text up to 1 MiB per file.
When there are several change groups, click either track in the change map
to jump to the nearest group in that document. The numbered list button or
**View → Go to Change…** (`⌥F7`) shows a short preview and the line ranges
for each change. Use the arrows to review the list and Return to jump.

**Compare Folders…** reviews two selected local folders in
display order. With two different local folders open side by side, clear the
selection and choose **Compare with Other Pane…** from the current pane's
context menu. The current folder goes on the left. If you select one folder,
the comparison uses that folder on the left instead.

Compare Folders matches exact names and looks at file sizes and modification
times. It shows a folder present on just one side as one row for that branch.
Use **Show** to look at one side's missing items, differences, or skipped
locations. Press `⌘F` to filter by a name or relative path within that view.
You can include hidden items and refresh the same pair. To inspect
the contents of a file difference, select it and choose **Open Text Diff**.
It reads the selected regular files and shows an empty side for a missing file.
Use **Open in Editor** to work on the left or right file directly. The editor
keeps any draft you already have open for that file. If the file has changed
since the comparison, refresh the report before opening it.
**Find Across Diffs** searches the visible list of comparable changes.
**Check Contents** also looks for byte differences in up to 64
same-sized file pairs, reading up to 1 MiB per file and 4 MiB in total. It
counts pairs it could not read or fit in that limit. Your current report stays
visible while it checks. **Stop** returns to that report. Select missing regular
files with the same parent folder, or select one and choose
**Select Related Missing Files** to select more in the same folder and direction.
The command respects the current path filter. Choose
**Copy to Left** or **Copy to Right** to queue them together under their
original names. **Review Copy…** shows the exact source, destination and file
list before you decide. Both sides must contain the parent folder. The report refreshes
when files are copied. **File → Undo File Operation** reverses a completed
group. When a name becomes occupied during a copy, the transfer results show
which files arrived and which need review. Refresh if a file or its folder
changed after the report.

### Git inside a folder

When you browse a supported local repository, the active pane shows its
checked-out branch or detached revision in the footer. Click it for Git tools
and a count of staged paths and conflicts. The same commands appear in
**File → Git**. The editor’s Files sidebar also shows the current branch in its
project heading.

Turn on **Show Git index counts in the footer** in Settings to see the
active pane's staged changes and conflicts as you browse. Traverse updates
the count for the checked-out repository, including after Stage and Unstage
in Traverse. Click the footer or refresh the folder to check again.

Turn on **Show Git badges in file lists and icons** in Settings to see **S**
for staged changes, **?** for untracked files and **!** for conflicts. The file’s
tooltip and accessibility label explain the mark. Traverse checks visible
files using local Git metadata.

Select one regular file and use **Stage Saved File…** in the Git menu to review
the index change. Traverse stages the bytes on disk, and unsaved edits stay in
the editor. **Unstage File…** restores that path's entry at HEAD. For a staged
addition it removes the entry, and for a staged removal it restores the index
entry without recreating the working file. Use the staged review to select a
file that is absent on disk.
In **Compare Working Folder…**, choose **Compare with Git Index** from View.
Select a regular file to stage its saved bytes in the same review. Select a
missing tracked file and choose **Stage File Removal…** to stage its absence.
Traverse checks the working folder, file and index again before it applies
either action.
The local editor offers the same actions in **File → Git**. It checks the
editor's saved file before staging. A replacement or an external edit asks
you to reload or review the file from the browser. The draft and its Undo
history stay in the editor.

These actions cover one whole file in an ordinary local checkout with a commit.
For a tracked file, Stage preserves the index's execute bit. Use your Git client
to stage a mode-only change.
The Stage check uses repository ignore and attribute rules. For clean filters,
line-ending conversion, global conversion rules, linked rename pairs, or
special index layouts such as sparse and split indexes, use your Git client.
Another Git writer or a change after the confirmation sends you back to review.

To stage one block, open **Compare Working Folder…**, select **Git Index**
and open the tracked file's text diff. Use **Previous**, **Next** or **Go to
Change** to select the block, then choose **File → Stage Selected Change…**.
Confirm the proposed index change. Traverse returns to the same file in the
working-folder review so you can open the remaining changes. To unstage one
block, open **Review Staged Changes…** against HEAD, select it in the file's text diff,
and choose **File → Unstage Selected Change…**. That block returns to its
HEAD version in the index. The working file keeps its changes.

Both actions use exact, detailed UTF-8 diffs with LF line endings, no BOM and
matching file mode. Choose **Show All Whitespace** to enable the selected-block actions.

Use **Compare With Local Branch…** from the footer to pick a branch and compare
it with your checked-out commit. For branches, tags or commits on both sides,
open **Compare Git Revisions…**. The comparison starts in your current folder.
Turn on **Compare entire repository**
to bring in the rest of the project. Swap the revisions to reverse the comparison.
Choose **Since Common Ancestor** to see what the right-hand revision introduced
since its shared base with the left. The left panel labels the actual base commit.
You can choose a commit directly when the local histories lack a unique base.
The summary shows changed files, affected subfolders and added and removed lines.
Select a text change and choose **Open Text Diff** to read both committed versions.
Press `⌘F` in Changes to filter by name or path on either side, including
both names of a renamed file. **Change Type** narrows the same list to
additions, modifications, removals or another change type. Find Across Diffs
uses the visible list, and the footer keeps the totals for the whole review.
**Return** opens the selected text diff.
When the list has several comparable files, use the header arrows or
`⌥⌘[` and `⌥⌘]` to review the previous and next file in the same window.
The sequence follows the visible Changes list from the time you opened it.
Use **Find Across Diffs** (`⇧⌘F`) to search that sequence by text. Start with
**Changed Lines**, or choose **All Lines** to include the surrounding text.
Search both versions or choose **Before** or **After**. Results show which
side and line matched, with counts for searched, skipped and remaining files.
Open the information button beside those counts to see which inspected files
were skipped. Try **All Lines** for files with grouped changes.
**Stop** keeps completed results. **Search More** picks up with the next
unfinished file. Narrow the search when it reaches the match limit.
Pick a result to open its file and select the match. Search reuses the exact
text shown for the file already open. Use **Refresh** to check that source again.
Traverse asks you to search again if another file changes before you open a match.
Switch to **Folders** to browse both committed trees. Open a folder in either
pane to follow the same path on both sides. Rows show differences in the current
folder, while the summary covers the full comparison scope. Select a file to
compare its committed text, including a file present on just one side.

Use **Compare Working Folder…** to compare the current folder on disk with a
local branch, tag or commit. Open a folder row to visit the same path on both
sides. The table checks names and types first and calls out entries that only
exist on one side. **Check Contents** compares the exact on-disk bytes of up to
64 file pairs in the current folder with Git's stored content, up to 1 MiB per
file and 4 MiB total. This check uses the bytes as saved, including line
endings. Pairs beyond the limits remain unchecked. Choose **Open Text Diff**
to read a selected text pair side by side. Reload the folder review when a
file changes on disk.

Choose **Git Index** in Compare Working Folder to see the file version Git
holds beside what's saved on disk. **Check Contents** compares their exact
bytes, including line endings, so checkout conversions can show as changes.
Reload keeps the selected path when it still exists. If the index changes
while a text diff is open, reload the folder before opening that diff again.
Use **Review Staged Changes** to inspect the Base, Ours and Theirs of an
unmerged index entry.

Press **Command-F** to filter the current folder by name or path. Use the
arrow keys to choose a result and Return to open it. After **Check Contents**,
**Hide Matching Files** leaves folder links, differences and unchecked files
in view. Escape clears the path filter and keeps the matching-file preference
for the current review. **Find Across Diffs** searches the visible files
against the chosen revision or index. It leaves your folder and selected row
in place when you return to the review.

Use **Review Staged Changes…** to compare the Git index with HEAD or a
different local branch, tag or commit. It starts in the current folder and can
expand to the entire repository. The same text viewer opens the captured
staged version. **Conflicts** lists the recorded Base, Ours and Theirs versions
for unmerged files. Pick two stages to compare, including sides where Git
records an absent file.

Select a file and choose **Git File History…** to review changes from a branch,
tag or commit. Use **Older Changes** and **Newer Changes** to move through
history. Press Command-F to filter this page by commit ID, message or either
recorded name. The timeline follows renames across pages and includes changes
introduced by first-parent merges. **Compare Change** shows the file before and
after one commit. **Review Whole Commit…** opens the selected commit's changed
files across the repository, with the timeline file selected. Merge commits
start at the first parent and offer the other parents in the review.
Command-click two rows on a page and choose **Compare Versions**
(`⌘↩`) to compare their recorded paths and text across a rename. **Open Version** opens
one row’s text in a read-only editor with Find and line navigation. To compare
the same path across branches, use **Open or Compare Revision** from a chosen
starting revision.
That picker can open the exact version or compare it with the disk, index or
unsaved buffer while keeping your place in the timeline. Use **File path** to
revisit an earlier name recorded in the timeline.

Use **Compare File Across Revisions…** from the file’s context menu or
**File → Git** to pick two versions of this path in one sheet. The comparison
opens directly with both pinned commits.

For one selected file, choose **File → Git → Compare Working File with
Revision…**, then pick a branch, tag or commit. Compare the current file on
disk, or choose **Compare Open Editor** to include its unsaved text. Refresh
keeps the chosen commit and rereads the selected local side.

To compare across history pages, select a version and choose **File → Set
Comparison Base**. Navigate to another version and choose **Compare with Base**
(`⌥⌘↩`). The base holds its original commit and path until you clear it or
close the history window.

In a Git checkout or a read-only Git version, place the caret on a line and choose
**File → Git → Show Commit for Line…**. See the local commit, author and original
path, including tracked renames. **Open Original Line** opens that version at
the recorded line. In an open draft, inserted lines can move a match down the
file. Traverse follows that match when it can identify the exact committed
line. Draft-only lines and ambiguous matches show a message in the editor.
If the line reaches the oldest available history, the result says so.

Under **File → Git**, choose **Compare Editor with HEAD** or **Compare Editor with Git Index**
to open a diff against the committed or staged version in one step. The HEAD
comparison keeps its original commit when you refresh. The index comparison
rereads the current staged version.

In the editor, **File → Git → Open or Compare Git Revision…** goes straight to
the branch, tag and commit picker. Open a read-only version or compare it
with the text in the open editor, including unsaved changes.

**Review Staged Changes…** and **Compare Working Folder…** also open from the
editor’s Git menu. They start in the current document’s folder. Turn on
**Compare entire repository** in the review window for a broader view.

From **Compare Working Folder**, use **Compare Revision with Open Editor**
for a file already open in Traverse. It compares that buffer with the exact
selected commit. **Refresh Editor** captures the same editor again while
keeping the original revision pinned.

Use **Open Working File** to edit the selected file on disk. An existing
editor keeps its unsaved text. If the reviewed file was replaced before a new
editor could open it, reload the folder and choose the file again.

Traverse uses Apple's Command Line Tools to read local Git objects. It keeps
your checked-out files and branch in place and works offline. Standard local
repositories and linked worktrees on the same volume support loose or packed
objects. Each linked worktree shows its own working files and index while
sharing the repository history. When Git is available, the active pane’s
footer shows its branch. Press F6 to reach it from the file list.
Open the branch menu to see staged and conflicted file counts. The counts follow
you within that checkout. They update when you return to its window, refresh,
stage or unstage.
Choose **Switch Checkout…** there to open another
existing checkout in the same tab. Back returns you to the previous folder.
From a subfolder, **Go to Repository Root** jumps to the top of the current
checkout in place.
Use **Browse Git Worktrees…** to open a checkout in a tab or beside your pane.
**Open matching folder** takes you to the same path inside that checkout when
it exists. Turn it off in the chooser to open the checkout root directly.
Git Tools visibility is adjustable in Settings → General.

Open corresponding folders in two worktrees of the same repository to get
**Compare Git Checkouts** at the divider and in **View**. It starts with each
pane's checked-out commit. You can switch to another revision inside the
comparison.

Open **Commits** in **Compare Git Revisions** to see commits unique to each
side. Select a commit to read the files it changed and open their text diffs.
For a merge, choose which parent to compare with. Commit lists use the local
history. Press `⌘F` to filter loaded commits by message or ID, then Return to
review the selected commit. The filter stays in place when you go back. The
file report respects the current folder scope.
From Changes, Folders or a commit's file report, open **Left File History** or
**Right File History** for the selected file. Its timeline starts at that side's
commit and follows the path recorded there. Reload keeps the starting commit
you chose, even when your checkout moves on.

**Git Tools → Git Folder History** starts with the current folder and checkout.
Pick another local branch, tag or commit to follow its first-parent history.
Older and Newer keep that choice while you page through commits. Open a commit
to see its changed files and their text diffs. **Show whole repository history**
widens the scope. A commit filter checks the displayed page and stays active
as you move between pages.

Appearance, native Glass controls and interface sizing are shared across the
browser and tools. Full, Reduced and Off motion let you choose how transitions
feel; system Reduce Motion takes priority. Enlarged controls and text adapt to
narrow panes and tool windows.

## File operations and recovery

Cut, Copy, Paste, Duplicate, Rename and New Folder work through the same operation
system. New Folder with Selection groups eligible items, while New File creates
an empty text file with the name and extension you enter.

For batch Rename, choose Add Text, Replace Text or Name and Number, then review
the Before/After list. Numbering follows the captured selection order; file
extensions can be kept. Regex and metadata-driven rename rules are future work.

Conflicts offer **Skip** and **Keep Both**, with explicit **Replace** and folder
**Merge** where supported. Keep Both chooses a new numbered name. Merge retains
unrelated destination items; skipped or changed source items can remain after
a merged move. Replace and Merge always require an explicit choice. Default
Skip/Keep Both preferences apply only to the supported ordinary conflict types.
If a file disappears during preparation or a new folder name is taken, the
originating folder’s footer explains what to do next.

The queue shows waiting work, the active operation and results needing attention.
When a transfer needs a choice, the status bar shows **Waiting for choices**.
**Show Choices** in Transfer Queue brings its original window forward.
Select waiting transfers and use **Move Earlier**, **Move Later**, or
Option–Up and Option–Down to change their priority together. The active
transfer keeps running.
To remove several transfers that are still waiting, select them and choose
**Cancel Waiting Transfers** from the context menu. This leaves the active
transfer and its files in place.
**Pause Queue** holds waiting jobs. **Stop** requests cancellation of the
active transfer and keeps its status visible while cleanup finishes. Existing
waiting jobs stay paused. If the stopped transfer settles and nothing is
waiting, the next transfer can start on its own. A separate **Pause Queue**
remains in effect until **Resume Queue**.
A partial or uncertain result stays visible rather than becoming a success.
When Traverse verifies a Copy or Move stopped before publishing an item, it
keeps that result in History. Completed items keep their own Undo, and the
transfer result can offer **Continue Remaining** for the checked items. If a
new item takes a destination name before you continue, free that name to use
**Continue Remaining** again in the same session.
If **Stop** takes effect before Undo changes a Copy or Move, the footer shows
the stopped result and the same **Undo** can be used again.
If the source or destination changes after conflict review, Traverse checks
the selection again. A refused or unreadable input during preparation
appears in that transfer’s Results while other queued transfers keep running.
In **Transfer Queue**, right-click one or more finished results and choose
**Dismiss Result** or **Dismiss Results**. **Clear Finished** clears settled
results shown in the queue. Both hide matching Results buttons in open
windows. Undo and Recovery records remain available in History.
If a resolved Recovery review still holds waiting work, choose **Resume** to
continue. Cancelling the last waiting transfer also clears that review’s hold.
An access or storage limit before publication can appear in Results when
Traverse verifies the outcome. An interrupted regular-file copy can stay in
**History** once Traverse verifies that it discarded its own incomplete
private stage. **Needs Attention** shows any stage or filesystem result
that still needs review.
If an operation-storage failure holds the queue, cancelling the last waiting
job clears that hold. The failure remains in Results.
When a settled transfer runs out of space or reaches a quota, the queue pauses
at the next job for that destination. Free space and choose **Resume**, move
a job for another destination ahead, or cancel the jobs waiting for the full
destination. If you paused the queue yourself, resume it when you’re ready.
An interrupted Rename that reached preparation only stays in **History**.
If an occupied name or Stop leaves the original in place and Traverse can
verify that no rename went through, the result needs no Recovery reminder.
Traverse also keeps a verified private Copy stage there when it never started
publishing. You can check the recorded paths or retained staging from History.
In Development, **Undo File Operation** reverses the files that a completed or
settled partial copy published from Traverse’s private staging. If Undo stops
between files, use **Undo** again for the remaining copies. **Results** shows
which files were published or stopped, including late name conflicts.

Open **Operation Recovery** to see **Needs Attention** for results that require
inspection, **Undo** for reversible changes, and **History** for all recorded
results. Needs Attention includes older unresolved operations even when
recent transfers all finished. Use **Load Earlier Reviews** to see more.
Use **Dismiss Reminder** to keep a review in History. A changed operation
can ask for attention again. From History, **Return to Needs Attention**
turns its reminder back on.
Select several eligible records to dismiss their reminders together. Use
**Dismiss All Reminders** to acknowledge eligible reviews throughout the
current operation history, including earlier pages. With a search filter
active, **Dismiss Shown Reminders** limits the action to the visible
matches. The operation records and retained copies stay available.
To keep eligible copies in one private staging folder on an external
APFS drive, select it in **Drives** and choose **Private Copy Storage…**.
Traverse checks whether the selected drive already has private copy storage
before asking you to set it up.
The volume must enforce ownership. Your account must own the top-level folder
and be able to write there.
A Copy can use this location for one folder or a selection of regular files
when every destination name is vacant in the same folder. Mixed selections
and transfers that start with a conflict use the usual staging rules.
Undo checks the same staging folder.
If Traverse cannot verify the registered storage folder, the drive’s copy
storage stays on hold with its existing registration and recovery history.
You can inspect retained data in **Operation Recovery**. File listings,
Search, and Storage Analysis leave the private staging folder out.
For an eligible Copy in the app's private storage in Development, choose
**Check Recovery Storage** before **Move Recovery Copies to Trash…**. This
ends Undo for that Copy. Published files remain in their destination.
Use **Find loaded operations** to filter the current section by the recorded
name, location, or operation. Use **Load Earlier Operations** to include more
History in the search.
Cloud downloads report a stopped transfer or an ordinary conflict in the
provider tab. Open Recovery when the local result has a pending review.
If history is temporarily busy or unreadable, the window keeps the last checked results.
Use **Refresh** to check the current history before taking an action.
Undo rechecks the current files and can refuse if they have changed or a
destination is occupied.
Open **Details & recovery storage** to check the selected operation’s stored
copies or see when it retains only empty staging folders for Undo.
If a storage check is unavailable, **Check Storage Again** retries just the
selected operation’s inspection.
Verify which operation owns an older retained folder with **Review Recovery Folder…**
in its contextual menu. Browsing the operation list only reads recorded history.
Exact retained Recovery folders are left out of automatic search, comparison,
and storage analysis. Use **Show Hidden Files** to reach the older adjacent
folder’s explicit review action.
For supported interrupted transfers, renames, local creations, downloads and archives,
**Check Locations** shows where the recorded item appears, whether a name is
empty, and whether another item occupies it. This check reads metadata and
leaves files and history in place.
**Reveal Item in Finder** checks the found item again before showing it.
Recorded paths are still available under **Details & recovery storage**.
For an eligible one-file Copy interrupted after publication, **Verify Output**
checks the destination against the recorded bytes and protection, then makes
Undo available.
If an interrupted Rename already has the checked new name, choose
**Keep New Name** to record that outcome and make Undo available. The file and
any edits stay in place.
If Traverse verifies the item at its original name and the intended name is
vacant or refers to that same spelling, **Keep Original Name** closes the
review in History. The item stays where it is.
For a checked local folder, Save As, download or archive found at its
intended destination, **Verify Output** checks the recorded contents and
protection. A verified result moves to History and becomes available to Undo.
For an interrupted local New Folder or Save As still in Traverse’s private
staging, **Finish Saving** can complete the operation at the recorded vacant
destination. Traverse checks the staged item and that name again before
saving. The finished result supports Undo.
Moving across volumes keeps the source until destination validation and commit;
a same-volume rename has different semantics. FAT-formatted destinations,
including some USB drives, currently cannot receive verified Copy or
cross-volume Move operations. Traverse refuses these before creating temporary
transfer files and keeps the source. The
[file-operation guide](../FILE_OPERATIONS.md) explains these integrity rules.

### Trash

Move to Trash uses macOS Trash. Choose **Trash** in the sidebar or the **Go**
menu and open **Moved with Traverse** to restore eligible groups and see where
they came from. Permanent deletion, where available, has its own confirmation.
Use **Filter loaded groups** to find a recorded item by name or original folder.
**Open Original Folder** checks the selected item’s recorded parent and opens
it in a new tab if it still matches.
**Show in Finder** checks the selected retained item at the Trash location
macOS gave Traverse, including on an available local volume. It leaves the
item in Trash.
For eligible local groups, select one item and choose **Restore Selected** to
leave the others in Trash. If a restore is interrupted, **Check Restore Outcome**
checks the recorded item in both locations without moving it again. If the item
is still in Trash and the restore name is now in use, choose **Restore As…**.
**Restore As…** restores the selected item under a different unused name in
its original folder and keeps the existing item in place. If a group restore
stops at an occupied name, items already restored stay in their original folders.
You can resolve the conflict and restore the remaining items from the same group.
In the local-user edition, the Trash window opens to **Home Trash**. It lists up
to 256 immediate items, including items moved by other apps. Refresh updates both
the list and the sidebar indicator. An open Home Trash list also checks for
changes after Traverse uses Trash or when you return to its window. Changes to
the open list can also refresh it while the sidebar indicator is off.
If access is denied, use **Full Disk Access…** to review Traverse in System
Settings, or open the Trash in Finder. The window remembers its last tab.
**Home Trash in Finder** opens the same
location for Finder’s Put Back and Empty Trash commands. For an eligible file
or folder, right-click its current Home Trash row and choose **Show in Finder**
to select that item directly. **Find in Recent Traverse Trash** opens the exact
recorded group and item when the current file or folder matches a recent
Traverse record. Restore is a separate action.
Use **Filter by name** to narrow the items already shown in Home Trash.
If the listing is partial, the count refers to the observed items.

The sidebar indicator uses item count by default. In **Settings → Operations →
Trash**, choose **Item count**, **File count**, **File size**, or **Off**, enter three increasing
thresholds if enabled, then apply the change. The indicator checks Home Trash
metadata. Item count measures its immediate entries. File count includes each
regular file name in enclosed folders. File size counts enclosed regular file
bytes once per underlying file. Other volumes are outside this
indicator. A limited or unavailable check is labelled in the sidebar tooltip
and Trash window. Saved editor versions and recovery copies have their own
review and removal rules.

## Archives

Open a ZIP in an archive tab, browse its folders, edit the virtual path and
preview selected members. Text and Hex read a complete member within their
size and read limits. If Text Preview can't show an eligible member as UTF-8,
choose **Preview as Hex** in the same window. Supported PNG, JPEG, GIF, TIFF,
BMP, WebP, HEIC, HEIF and PSD previews use
the native preview window.
Browsing names does not extract the archive.
In a TAR, open a symbolic or hard link to see its stored target in
**Properties**. The target appears as plain text.
Use **Browse Archive** to inspect and copy members of ZIP-based packages,
including JAR, EPUB, CBZ, Python wheels, AAR, APK, IPA, NuGet, VSIX, XPI and
KMZ. It also works with DOCX, XLSX, PPTX, ODT, ODS and ODP documents.
These packages keep their default application for ordinary Open.
Editing is available for supported ZIPs and TARs.
In public builds, Open hands XZ and Zstandard TARs to the macOS default app.
Development builds can also work with bounded TAR.xz archives. On eligible
archives, **Save** edits the text member in place and keeps the earlier
archive for Undo. **Save TAR.xz Copy…** writes a separate archive and follows
that copy in the editor. When creating or editing a marked TAR.xz, or adding a
marked local file, Traverse checks macOS protection on the resulting archive.

Eligible ZIP edits include file/folder Rename, batch Rename, Add, Remove, Create
File, New Folder, New Folder with Selection, and internal Copy/Cut/Paste.
Original Update and Save ZIP Copy Instead share a review. The copy leaves the
original unchanged; Original Update uses recorded staging and recovery. An
unsupported archive, unsafe name or changed original can refuse the edit.
Existing folders are not silently merged during ZIP member changes.

Quick Compress performs the common task with current preferences; ZIP is the
default. Operations also lets you choose TAR, TAR.gz or TAR.bz2.
The command shows the chosen format and numbers occupied names. Compress… opens
the full options. Extract to the named folder uses a fresh sibling destination.
If the archive contains just one folder with that name, its contents go straight
into the destination. **Extract…** opens the destination review. Copy/Paste from
an archive to a local pane uses that same checked extraction path. One selected folder
arrives by its own name; groups retain their archive paths inside a new folder.
While browsing an archive, choose **Extract Beside Archive** from the selection's
menu or **File → Archives** to copy it next to the original archive. Existing
names get a numbered alternative. Use **Extract Selected…** to choose a different
destination.
Separate ZIP and TAR windows use the same clipboard as their Explorer workspace.
Refreshing a folder in a separate archive window keeps its name filter and
sort order. If the folder has been removed, the window reopens at the root.
Copy can deliver a selection into a local pane; Cut stays in its original
archive. Paste also accepts copied local files through the Add review. Closing
the source archive window expires its captured member selection.

Select two text members and choose **Compare Text Files…** to open the native
diff. Use archive-wide search to select members in different folders. The
viewer reads up to 256 KiB per member and supports UTF-8 text in ZIP and plain
or prepared gzip and bzip2 TAR. In development builds, prepared TAR.xz supports
the same comparison. Select both members again after the archive changes to
review the updated versions.
To compare across two archive panes, select one text member in each pane and
choose **Compare Selected Text Files** on their divider. ZIP and supported TAR
members can be compared together. The diff shows the archive and member on
each side.
To review the folders instead, choose **File → Compare → Compare Archive
Listings** or use the divider while both archive panes show their folders
without a name filter. The comparison includes names, kinds and recorded file
sizes for up to 1,024 immediate items per folder. Use **Check Archive** to
inspect member data.
You can also compare one member with a text file in a regular folder or a
sync folder in the other pane. If the file is online only or iCloud has a newer
version, get the latest version first. The comparison opens both sides for
reading and keeps the previous result if either source changes.

In the archive's **More** menu, **Test ZIP Contents** checks recorded sizes and
checksums. Choose **Check Selected ZIP Contents** from **More** or the
selection's context menu to check just those file bodies, including files
inside selected folders. Both ZIP checks verify the archive's header layout.
**Check TAR Contents** reads a plain TAR and checks its headers, up
to 1 GiB. For a prepared compressed TAR it also checks the original stream
against the catalog's decoded bytes. TAR has no per-file checksums. Both
commands run locally and leave the archive packed. Choose **Stop** to cancel
while keeping the current listing.

| Format | Browse and preview | Create or change |
| --- | --- | --- |
| ZIP | Folders, supported text/hex/images, extraction and internal pane copies | ZIP creation and supported member edits; eligible text members open in the editor |
| Plain TAR | Folders, supported previews, extraction and internal pane copies | Creation and supported member editing |
| Gzip TAR (`.tar.gz`, `.tgz`) | Bounded preparation, folders and supported previews; deliberate Open requests preparation | Creation and supported member editing |
| Bzip2 TAR (`.tar.bz2`, `.tbz2`, `.tbz`) | Bounded preparation, folders and supported previews | Creation and supported member editing |
| XZ TAR (`.tar.xz`, `.txz`, development builds) | Bounded preparation, folders, previews and extraction | Creation and supported member editing |

TAR supports Rename, batch Rename, Remove, Duplicate, Move,
Add, Group, Create File/Folder and internal Cut/Copy/Paste, plus text editing in
plain or prepared compressed TARs. These reuse the ZIP workbench and editor.
Keep Both is the default when adding files; Replace Files is explicit and never
merges folders. Compressed TARs offer compression choices, while bzip2 edits can
keep the current setting. Eligible original updates, local copies and Finder
exports support guarded Undo after restart. Older releases have a smaller archive feature set; see their
release notes when using an earlier download.

Archive size, metadata and member-type limits apply. Compressed preparation uses a
bounded temporary copy and is not started by passive tab restore or merely
searching filenames. Deliberately opening a supported compressed TAR, including
a search result, also requests preparation. Stop cancels that
request; returning to a changed archive passively asks for Prepare again.
**Preview PDF** shows the first page and page count of an eligible archive
member, with the same Zoom and Fit controls as image previews.
Encrypted archives, ZIP64 and unsupported member metadata may be refused by a
particular write route. A ZIP external drag and a remote external drag are
different capabilities; this guide does not promise remote-to-Finder delivery.
Public 0.3.0 also lets you drag files and folders from plain, gzip or bzip2 TARs
into Finder, with guarded Undo after restart. This is separate from supported
archive copies into a Traverse pane; older downloads have a smaller feature set.

## Text editor

Use **View → Editor Sidebar** or `⌘\` to show Files and Open in a local editor.
Files starts at the containing folder or the detected Git repository. It lists
one folder at a time as you expand the tree. Open brings an existing document
forward, with a dot beside an unsaved edit. Press **F6** to move between the
outline and text, and **Return** in the outline to expand a folder or open a
file. A new document opened from the sidebar keeps the same project context.
**View → Project Files** and **View → Open Editors** show and focus those lists.
**View → Reveal Current File** opens Files, expands the current document’s
parent folders and selects its row.
You can start new local editors with the sidebar visible in Settings → Tools →
Editor Defaults.

Use **File → Open Project File…** (`⌘P`) to find a file by name inside the
same project, including subfolders. Type, select a result with the arrow
keys, and press **Return** to open it in Traverse. **Escape** returns to your
editor. The picker reads filenames and metadata within the shown folder and
checks the selected file before opening it.
You can type word initials, such as `eht` for `EditorHTTPTrace.swift`. Exact
names and literal fragments appear first.
Append `:line` or `:line:column` to jump directly to a text position, as in
`Settings.swift:42:8`. Type `\:` to search for a literal colon. Previous Text
Location takes you back to the editor you opened the picker from.

Use **Edit → Search Scope → Find in Project…** to search supported text files on disk in the
current project folder. Selecting a short, single line of text fills the
search field in project and folder searches. Return starts the search, then
opens the selected match. Match Case and Whole Words narrow the results.
Use the file-type menu to search one language or text family. Choose **Search
More** to check the next batch and keep the matches you have. The panel shows
how many files it searched, how many it skipped, and which limits it reached.
For unsaved text, use **Find in Open Editors**.
Enter a relative path such as `Sources/Models` in **Folder** to search only that
part of the project. Clear the field to search the entire folder again.
Project file, text and declaration searches skip nested `node_modules`,
`.build`, `DerivedData`, `.venv` and `__pycache__` folders by default. Turn
on **Include generated folders in project searches** under Editor Defaults
to include them. The hidden-files setting still applies.
To narrow the search to one subtree, right-click a folder in the Files
sidebar and choose **Find Text in Folder…**. With that folder selected, the
same action is in **Edit → Search Scope → Find in Selected Folder…**.

Use **Go → Find Project Declarations…** to look for a named function or type
in the same project folder. Type part of the name or its initials and press
Return. Traverse reads supported source files in batches, including Swift,
Rust, Python, JavaScript, TypeScript, Scala, Groovy and C-family files.
Free-form Fortran search also finds named modules and programs.
Use the file-type menu to narrow to one
language. Open a result with Return. If it points
to a draft you already have open, Traverse checks the declaration in that
draft before moving the caret. **Previous Text Location** returns you to the
editor you were using.

Choose **Outline** in the sidebar or use **View → Document Outline** (`⇧⌘O`).
Type in **Find in Outline** to narrow the list of recognized code declarations,
Markdown headings, JSON/JSONC keys, YAML block keys, or INI and TOML sections
and keys. TOML includes quoted and dotted keys and repeated table headings.
AsciiDoc and reStructuredText list headings by section. BibTeX lists citation
keys. Gettext catalogs (`.po`) and text templates (`.pot`) list messages by
source text and context. Choose one to move the caret into its translation.
The Outline identifies empty translations and entries marked fuzzy. Open a
Gettext template explicitly in Traverse if the `.pot` extension opens another
app by default.
PHP scripts (`.php`) and templates (`.phtml`) highlight PHP regions and list
namespaces, classes, interfaces, traits, enums, and named functions or methods
in the Outline. Bracket matching, folding, auto-pairing and code indentation
follow PHP code within the template. Brackets in HTML, strings and comments
are treated as text. **Fill PHP Call Arguments…** reviews a direct call to one
recognized function in the same draft and inserts editable fields for its
required parameters. Optional and variadic parameters are skipped. Press Tab
to move through the fields, or Undo to remove the insertion.
OpenSSH configuration files named `ssh_config` or `sshd_config` highlight
directives, quoted arguments, and comments. Use the Outline or folding
controls to navigate `Host` and `Match` sections in the open file.
When you open a `.env` file in Editor, the Outline shows variable names and
the folding controls collapse multiline values. Use **Go → Go to Environment
Variable Declaration** on a direct `${NAME}` reference, or **Find Environment
Variable References…** from a name. These commands show names and line numbers
in the open draft. They cover unquoted and double-quoted single-line values
and leave the values unevaluated. Project Text Search skips these files.
Gherkin `.feature` files show English features, rules, scenarios and examples
in the Outline. Fold their bodies from the gutter. Editor highlights steps,
tags, tables and doc strings while preserving the source as text.
Hurl request files highlight request lines, response status, headers,
sections and variable placeholders. The Outline groups captures and
assertions under their request and folds the complete entry. URLs and
referenced files stay as source text.
In `nginx.conf` or `*.nginx.conf`, press **F12** on a literal `proxy_pass`
upstream name to jump to its unique declaration in the current HTTP or stream
context. Use **Find nginx Upstream References…** or **Shift-F12** from a
declaration or a reference to list its literal uses in the current draft.
The Outline follows nested blocks such as `http`, `server`, and `location`.
Include arguments stay as text in the editor.
Perl scripts, modules, and PSGI files highlight source and list named packages,
classes, subroutines, and methods in the Outline. Fold a completed body from
the gutter or **View → Code Folding**. The editor treats quotes, here-documents,
POD, and data sections as text and does not run the script.
R scripts and `.Rprofile` highlight source and list named functions in the
Outline. Multiline function bodies fold. The Markdown preview for `.Rmd` and
`.qmd` also highlights R chunks without evaluating them.
**Fill R Call Arguments…** inserts editable, exact-name values for required
parameters of a direct call to a recognized braced function in the open draft.
Piped calls, defaults and variadic arguments are left for you to supply.
Julia `.jl` files highlight source, list named declarations in the Outline,
and fold completed blocks, including short methods with a block body.
**Show Call Parameters** finds local Julia declarations and can highlight
the current positional or named argument. **Fill Julia Call Arguments…**
separates the required positional and keyword fields for a single recognized
top-level call. Press Tab to move through the fields or Undo to remove the
insertion. Markdown and Notebook previews display highlighted Julia code.
Typst `.typ` files highlight source, list headings and named bindings in the
Outline, and fold sections. Paths, links, and imports stay as source text.
The editor recognizes `.fish` files and fish shebangs, highlights shell
source, and lists functions in the Outline. You can fold completed multiline
functions and toggle `#` comments without running the script.
Nushell `.nu` files and `nu` shebangs show commands, known externals, modules,
aliases and type aliases in the Outline. Completed command and module bodies
can fold. Interpolated and raw strings stay literal in Editor.
CUE `.cue` source highlights definitions, constraints and strings. Use the
Outline to jump to directly named fields and definitions, or fold completed
structs and lists. Imports and expressions are displayed as source.
Open `.pkl` or `PklProject` for Pkl highlighting and Toggle Line Comment.
The Outline lists written module names, classes, type aliases, and functions.
Imports and expressions stay as source.
Open `.f90`, `.f95`, `.f03`, or `.f08` for free-form Fortran highlighting
and Toggle Line Comment. The Outline shows programs, modules, derived types,
interfaces, and procedures. Fold completed bodies while keeping their
continued declarations and closing statements in view.
**Show Call Parameters** identifies a direct `CALL` to a recognizable local
subroutine in the same draft, including continued calls and keyword arguments.
For an empty single-line call to a subroutine contained in the current
program unit, **Fill Call Arguments…** inserts editable keyword fields for
the written parameters. Use Tab to move through the fields.
Open `.prisma` files to highlight Prisma fields, types and attributes. The
Outline lists declarations and fields in the current schema or contract, and
completed blocks can fold. Opening the file runs no Prisma command.
Place the caret on a field’s type name and choose **Go → Go to Prisma Type**
to jump to its declaration in the open schema. **Find Prisma Type
References…** lists fields that use the same declared type. The commands
work with the current draft and leave ambiguous or undeclared types alone.
The editor’s code bracket and indentation options also apply to Prisma and
WGSL, while comments and strings keep literal typing.

SubRip `.srt` and WebVTT `.vtt` files highlight timestamps and list
cues in the Outline. Use **Go → Go to Subtitle Time…** to jump to the cue
active at a playback time such as `01:25.500`. When cues overlap, Traverse
jumps to the first in the draft and reports the number of matches.
**Edit → Shift Subtitle Timings…** accepts a signed
millisecond offset and moves every cue by the same amount in one undoable
draft edit. Caption text, cue settings and line endings stay intact. Check
any timing issues shown in the draft before shifting. WebVTT inline timestamp
tags require a manual edit.
Use **Edit → Copy as WebVTT** or **Copy as SubRip** to copy a converted
plain subtitle draft. The conversion keeps the timing and caption text in
cue order. Format-specific cue settings, markup, metadata, and custom
WebVTT identifiers require manual conversion.

Use **Edit in Traverse** on an iCalendar `.ics` file to read or edit its source.
The outline lists events, tasks, time zones and other calendar components.
Fold a completed component to focus on the rest of the file. Traverse keeps
the normal Open action available for Calendar and displays attachments and
recurrence rules as source text.

Use **Edit in Traverse** on a `.vcf` or `.vcard` contact file to work with
its source. The Outline lists each contact by its display name, and completed
cards can be folded. Traverse recognizes vCard syntax in an opened `.vcf`
from its header. The normal Open action still uses the system association.
Photo and link properties stay as source text.

Linux `.desktop` and `.directory` files have highlighted entries, a
foldable group outline, and structural checks for malformed or duplicate
entries. The editor displays command values as text.
Systemd unit files such as `.service`, `.socket` and `.timer` highlight
directives and comments. Use the Outline or folding controls to navigate
sections. Continued value lines stay with their original directive.
For `.log` files, **Text Log** highlights common levels and lists warnings,
errors and faults in the outline. It recognizes prefixes such as `[WARNING]`,
`ERROR`, and a level after a date and time. Use **Next Outline Item** to walk
through them in file order.
Press **Return** to jump to the selected entry. **Escape** clears the query
or returns to the text. The outline follows your open text, including unsaved
edits. Its accent marks the section containing the caret. **Reveal Current Item
in Outline** shows that row without moving the text caret. In Markdown, both
hash headings and underlined headings can appear here. Folding an underlined
section keeps its full title in view. In JavaScript and TypeScript the outline
also recognizes direct arrow and function assignments with a single-line
header, plus named types in TypeScript.
In Swift it can also find a function whose name starts on the line after
`func`. Find in Current Scope can use that function when its body opens on
the recognized signature line.
In C, C++, Objective-C and Objective-C++, it recognizes named type definitions,
functions with simple headers, and Objective-C class and protocol headers.
Clang module maps show named modules, submodules and external declarations in
the outline. Swift module interfaces open with Swift syntax, and
**Package.resolved** opens as JSON for inspecting the recorded dependency pins.

Place the caret in a code name and press **F12** or choose **Go → Find Declaration
in This File**. The editor uses the current file's outline. When the name
repeats, choose the signature and line you want. **Previous Text Location**
returns to the original caret.
Inside a recognized Python method, this also looks for `self.method` and
`cls.method` declarations in the surrounding class.
For `super().method`, Traverse can find a declaration and offer argument
fields when the class has one directly named base declared in the same draft.
This follows the draft’s declarations. Python resolves the actual method when
the program runs.
Local name completion and optional inline suggestions use the same class
scope for recognized `self`, `cls`, and `super()` method names. Python type
stubs (`.pyi`) open with Python’s highlighting, outline and syntax tools.
Python type statements such as `type Entries[T] = list[T]` appear in the
Outline and local name completion. Choose their declaration to jump to the
statement in the current draft.
For checked Python declarations such as `def convert[T](value: T)`,
**Show Call Parameters** includes the type parameters in the signature.
**Fill Call Arguments** uses the required runtime arguments at a supported
direct call or bound method. A checked local generic class can also show its
type parameters and help fill the arguments declared by its `__init__`.
In a recognized Swift type method or instance method, explicit
`self.method` uses matching methods in that declaration for **Find
Declaration**, name completion and call parameters. Type and instance
methods have separate matches. Inheritance and extensions need the compiler
to resolve them.
In Dart drafts, the outline shows recognized direct methods under their class
or other named type. The editor can keep both the type and method headers
visible as you scroll through the method body. **Show Call Parameters…**
can show a direct class method at an explicit `this.method(...)` call in
that class. **Fill Call Arguments** also works for an empty explicit `this`
call when the draft has one matching method. It inserts the required values
and leaves optional ones alone.
In Kotlin, both commands also understand a direct `this.method(…)` call in
the body of a recognized class or object method. The editor uses declarations
in that type. At a checked empty call it can fill the required named arguments
while leaving optional and variadic arguments untouched.

In HTML, press **F12** inside a literal fragment link such as `#details` to
jump to its anchor in the current draft. From the anchor, **Shift-F12** lists
links that point to it. In CSS, SCSS and Less, **F12** follows a custom
property inside `var()`. **Shift-F12** lists the current draft's references
to the selected custom property. When a stylesheet has several matching
declarations, choose a source location from the list.

In a direct Swift, Python, Kotlin, Dart, Go, Rust, JavaScript, TypeScript, PHP, R or C-family
call, choose **Go → Show Call Parameters…** (`⌃⇧Space`) to see matching
signatures from the current draft. C-family help uses recognizable free
function definitions. PHP help covers local functions in the global namespace,
including named arguments and variadic parameters. R help uses exact argument
names and clear positional arguments in calls to functions in the current file.
Traverse shows the argument position and a possible parameter when it can
check the separators or a written label. Use **Go to Declaration** to jump to
the selected signature’s source or **Copy Signature** to copy its text.
In Elixir, the command shows signatures for parenthesized calls to `def` and
`defp` functions in the current module. It includes the piped value when
highlighting the active parameter of a direct pipeline call.
In PowerShell, **Show Call Parameters…** reads inline parameters and
`param(...)` blocks for a unique function called directly in the current
script. An exact written flag such as `-Quiet` highlights its declaration.
**Fill PowerShell Call Arguments…** adds editable values for simple mandatory
named parameters. Place the caret after a bare local function name and press
Tab to move through the inserted fields. Both commands read the open draft
without starting PowerShell.

After typing part of a name, press **F5** or choose **Edit → Complete Name in
This File**. If more than one declaration matches, choose a name with the arrow
keys and Return. Escape keeps what you typed, and Undo restores the prefix after
a completion.
For names in another file, use **Edit → Complete Name from Open Project
Files…** (`⌥F5`). It checks the current outlines of up to 16 other open files
in the same project and language, including unsaved declarations. The choices
show the source file and line. Longer lists let you filter by name or file.
The command reads those open drafts and leaves
the other files alone.

**Go to Symbol in This File** (`⌃⌘O`) filters the current outline without
opening the sidebar. **Go to Symbol in Open Editors** (`⌥⌘O`) checks your
open outlines and shows the file and line for each result. Both include
unsaved edits. Type a name or its initials, such as `dos` for
`draftOnlySymbol`. Press Return to jump, then use **Previous Text Location**
to return to your original caret.

**Go → Find Name in Code…** (`⌥⇧F12`) lists the same identifier spelling in
the current draft and skips comments and strings recognized by its syntax
highlighting. The list includes context, line and column. Choose a match to
jump without changing the draft. Matching names can refer to different
declarations. In C#, the search keeps a verbatim name’s leading `@` and skips
preprocessor directives, comments and strings. It matches the spelling you see
in the draft.

**View → Problems** shows the current draft’s reported issues in the local
editor sidebar. Filter by the message and press Return to jump to the line
and column. For a repeated JSON property, right-click the issue and choose
**Go to First Property** to find the earlier definition. Right-click an issue
to see its available repair. Supported JSON
punctuation and XML end-tag fixes edit the draft and can be undone. The
sidebar distinguishes a clean check from a draft without a current report.

In a valid JSON or JSONC draft, select a property name and choose **Edit →
JSON → Find Matching JSON Properties…**. The picker lists the same decoded
key in other objects and shows each JSON Pointer. Choose a match to select its
property name in the draft.

**Go → Problems in Open Editors…** gathers the issues reported for open
drafts. Filter by issue text or filename and press Return to jump to a
current result. It uses live or manually checked reports from your open
editors.

**Show indent guides** in Editor Defaults draws a line at each full indent in
code. Guides follow your tab width and stay in the leading whitespace, including
when a long line wraps.
**Highlight current line** follows the caret, including when the caret moves to
the next visual row of a wrapped line. The highlight clears when you select
text or move focus away. You can turn it off in Editor Defaults.

Choose **View → Show Whitespace Marks** to see space dots, tab arrows and hard
line breaks in the current editor or both sides of a text comparison. **Show
whitespace marks** in Editor Defaults sets the starting value. This display
leaves text, wrapping and comparison rules in place.

From the indentation control or **Edit → Lines**, use **Convert Indentation
to Spaces** or **Convert Indentation to Tabs** to rewrite leading whitespace
at the editor's current tab width. A selection limits the conversion to the
lines it touches. With a caret, the command applies to the whole draft. One
Undo restores the original indentation.
In Swift, Python, Go, Rust and TOML, the conversion keeps indentation
inside recognized multiline string literals, including their closing lines.

**Use Project Indentation…** reads local `.editorconfig` rules along the path
between an open file and the project folder you choose. It applies tabs or
spaces to this editor, with separate indentation and tab widths from 1 to
16 columns. It checks only that folder chain, honors `root`, and leaves the draft
text and editor defaults in place. Choose **Use Editor Settings** or another
indentation option to clear the project choice. Reloading also clears it.

**Apply Project Whitespace…** reads the selected project’s
`trim_trailing_whitespace` and `insert_final_newline` rules for the current
local draft, up to 256 KiB. Review the affected lines and final line breaks,
then apply the changes in one Undo. The command keeps the draft’s encoding,
line-ending format and existing indentation. Changes stay in the editor
until you save.

Local signed Preview and Development can check an open draft up to 256 KiB
with the installed tools. **Check with Python 3** uses the Apple Python version
on the Mac. **Check with Python Using…** uses the installed interpreter’s
best-effort compatibility mode for a selected Python 3.7–3.14 grammar.
Exact coverage varies by interpreter version. The check keeps Python’s scope
diagnostics and neither runs the draft nor imports its modules.
Use **Edit → Lines → Insert Python Docstring** on an eligible class or
function header. Traverse uses the body’s indentation and selects the summary
so you can start typing it. Existing documentation stays in place.
**Check with Swift Parser** checks Swift syntax. **Check with Swift Using…**
chooses Swift 5 or Swift 6 language mode for the current draft using the
installed Apple compiler. The check parses the draft without loading its
imports. Bash and Zsh
drafts use the corresponding Apple shell parser. Traverse selects Zsh for
recognized filenames or a Zsh shebang, and reports syntax issues without
running the draft or loading shell startup files.
**Format Swift Draft** uses the installed Apple Swift formatter and the
editor’s tab or space setting. It formats the open buffer with the tool’s
code rewriting rules turned off. Undo restores the previous draft.
The corresponding C, C++, Objective-C and Objective-C++ commands use
Apple’s Clang formatter with the editor’s indentation settings. The
formatter reads the open draft from memory and preserves include order.
Use **Format Swift Selection** or the matching C-family command to format only
the lines touched by a selection. Traverse applies the result as one undoable
edit when the surrounding text is unchanged.
Use **Check with Clang** separately to see compiler diagnostics.
In **Go → Review Issues…**, select a finding and choose **Copy Issue** to copy
its line, column and message.
Choose **Edit → Check with Clang Using…** for a one-time check in C11, C17,
C23, C++17, C++20, or C++23, as appropriate to the draft’s language and the
installed Apple compiler. The check uses the current draft and does not load
headers from its project or run the program.
**Check with Clang** supports standalone C17, C++20, Objective-C (`.m`), and
Objective-C++ (`.mm`) drafts. It reports syntax and compiler diagnostics in
the open draft. The Objective-C modes use ARC and support blocks. Header
lookup and project build settings are unavailable in this check. Review the
reported issues and choose **Go to Issue** or **Apply Fix** when the selected
issue has a short, single-line suggestion. Apply one undoable edit at a time
and run the check again to update the remaining issues.
**Check as a JavaScript Script** uses the Mac’s JavaScriptCore parser for a
classic script. It reads the open draft without running it or loading other
files. Choose it to jump to the line of the first reported syntax issue.
**Check as a JavaScript Module…** checks an open `.mjs` or `.js` draft with
a signed Node.js 24 executable you choose. It parses the draft in module
mode and can jump to the first syntax error. Imports stay unopened and
the draft remains in memory during the check.
**Check TypeScript Module Syntax…** checks an open `.ts` or `.mts` draft
using a signed Node.js 24 executable. The check covers standalone modules
whose type syntax can be erased. Imports stay unopened, and the check does
not run the draft or perform type checking. Parser messages appear in the
editor status when the tool cannot supply a source position.
The corresponding **Check JavaScript CommonJS Syntax…** and **Check TypeScript
CommonJS Syntax…** commands are for `.cjs` and `.cts` drafts. They check the
function body that Node uses for CommonJS. The TypeScript check supports
erasable types. A call to `require` stays unopened.
**Check with Ruby** uses the Apple Ruby version installed on this Mac to
compile the open text and report its first syntax error.

When scrolling through a Markdown heading, INI or TOML section, JSON/JSONC
container or a recognized block in Swift, Python, Go, Rust, JavaScript,
TypeScript or C-family code,
the editor can show its scope beside the file path. Click it or choose
**Go → Go to Visible Scope** to jump to its start. **Show scope while
scrolling** controls it in Editor Defaults.

While editing Markdown, choose **View → Markdown Preview** (`⇧⌘V`) to see the
current draft, including unsaved edits. The preview sits beside the editor in
a wide window and below it when space is tight. Select part of the preview and
use **Go to Source** to return to that paragraph, heading or code block.
Use **Show in Preview** to jump from the editing caret to its rendered block.
Both commands are also in **Go**. Press **F6** or **Shift-F6** to cycle between
the source, preview and open editor sidebar while keeping both text selections.
Fenced code with a recognized language uses the editor’s syntax colors.
Images appear as descriptions, links display as text, and the preview makes
no network requests. It supports drafts up to 128 KiB.
Choose **View → Review Markdown Links…** to find a link or image by its label
or destination in the open draft. **Go to Source** jumps to its location in
the editor without opening the destination.

In an HTML draft, use **HTML Tags** in the toolbar or **Edit** menu to wrap
selected source in a heading, paragraph or inline style. With only a caret,
Traverse inserts the tag pair and puts the caret between them. **Bold** (`⌘B`)
and **Italic** (`⌘I`) use `<strong>` and `<em>`. Choose **Insert HTML Link**
(`⌘K`) for a web address, email link or relative path. Each edit has one Undo.

Select text on one Markdown line, then use **Bold** (`⌘B`), **Italic** (`⌘I`),
**Strikethrough** or **Inline Code** in the toolbar. Select a whole formatted
span to toggle Bold, Italic or Strikethrough off. Inline Code keeps the selected
backticks and spaces. Use **Insert Markdown Link** (`⌘K`) to link the selection
to a web address, `mailto:` link, relative path or heading anchor.
Use **Text Style** on a standalone Markdown line to choose a heading, body
text, bullet, numbered item or quote. The text and its inline formatting stay
in place. In a narrow window, **Text Style** also offers the selection commands.
The commands use the same 128 KiB limit as Preview. Undo restores the original
draft in one step.
Choose **Code Block** on a blank line to start a fenced block, or select
complete lines from one or more standalone blocks to enclose them as literal
code. If the selected text contains backticks, Traverse picks a wider fence.
Choose **Checklist Item** in **Text Style** to turn a standalone line into
an unchecked task, or **Toggle Checklist Item** on an existing task. Preview
shows its checked or unchecked state.

Use **Text Style → Insert Table** on a blank line to start a Markdown table
with two columns. The first header is selected so you can type over it.
Select whole tab-separated lines with the same number of columns and choose
**Convert Tab-Separated Selection to Table** to use the first line as the
header. To change the alignment, place the caret inside the text of a cell and
use **Text Style → Align Table Column**. Preview follows the table's alignment
and keeps blank cells in their columns. One Undo restores the draft.
Choose **Insert Table Row Below** from a table header or body row to add a row
with the existing column count. Type to replace the selected first cell.

For HTML, choose **View → HTML Preview** (`⇧⌘V`) to read the current draft
as headings, paragraphs, lists and tables. Links and image descriptions are
plain text. The preview shows structure without applying CSS, running scripts
or loading resources. **Go to Source** and **Show in Preview** work in both
HTML and Markdown. Turn on **Follow Source Scroll** from the preview toolbar
or View menu to keep the rendered section beside the source as you scroll.
Turn it off to scroll each pane independently.
In Markdown, source navigation can follow individual lines of a paragraph or
an unindented fenced code block, even when the rendered block starts earlier.
HTML headings with a unique source location appear in the editor’s outline.
Use the outline to jump to a section or fold it while working through the page.
Source highlighting distinguishes text inside script, style and textarea
elements from the surrounding HTML tags.
Select text in either rendered preview and choose **Edit → Copy Styled Preview
Text** to paste it with formatting in other apps. Plain text is also available
to the receiving app. Link labels stay as text.

In a Jupyter `.ipynb` document opened in Traverse's text editor, **View →
Notebook Source Preview** (`⇧⌘V`) shows Markdown, code, and raw cell source.
**Outline** lists checked cells by type with a short source excerpt. Select a
cell there to jump to its JSON even while the preview is closed.
Use **Go to Source** to jump to a checked cell in the JSON. The preview
also follows the exact cell under the editing cursor when you choose **Show in
Preview**. Saved outputs and attachments are omitted, and cells are never run.
Place the cursor in one cell in the source editor and choose **Go →
Copy Notebook Cell Source** to copy the decoded text with its indentation
and line breaks. Markdown is copied as written.

Choose **View → CSV Preview** or **TSV Preview** (`⇧⌘V`) to see the current
draft in columns. Preview keeps empty cells and shows formula text literally.
CSV accepts quoted commas, quotes and line breaks within cells. TSV uses
literal tab separators. Select any row and choose **Go to Source** to reach
the start of its record. Preview supports up to 12 columns and 2 KiB per cell,
within the same 128 KiB draft limit.
Malformed CSV quotes and rows with a different column count show up as you
edit. **Show issues while editing** in Editor Defaults controls this.
Use **Check** in the toolbar or **Edit** to review issues and jump to the
affected rows.

In the source editor, put the caret in a cell and choose **Go → Find Matching
Cells…** to find the same value in that column. The chooser shows each cell
address and jumps to its original text. Matching respects case and spaces,
and recognizes ordinary and quoted CSV spellings of the same value.

With the caret in one record, use the **Edit** menu to choose **Insert Row
Above**, **Insert Row Below**, **Duplicate Row**, **Move Row Up**,
**Move Row Down**, or **Delete Row**. Moving keeps the separators and quoted multiline cells
intact, and follows the moved selection. Inserting adds an empty
record with the same number of columns. Duplicating keeps quoted cells and
embedded line breaks. Each action is one undoable draft edit.

Use **Edit → Table Columns** with the caret in one cell to insert an empty
column before or after it, duplicate it, or delete it. These commands edit
every row, including the first, and preserve the original spelling and line
breaks in the other fields. **Rename Column Header…** changes just the first
row’s cell in the selected column. **Move Column…** reorders the column.

Use **Sort Rows…** to sort a CSV or TSV draft by a column. The first row stays
in place by default. Sorting ignores letter case, puts `2` before `10`, and
keeps records together even when a cell contains line breaks. **Undo** restores
the previous order. Your file changes when you save the draft.

Use **Go → Outline** to jump to the previous or next outline item with
`⌥⌘↑` or `⌥⌘↓`. **Go to Enclosing Scope** jumps from the caret to
the start of its recognized block, and choosing it again moves up a level.
**Go to Task Comment** finds `TODO` and `FIXME` at the start of comment text in
the current draft, including trailing comments. If there's just one, Traverse
jumps straight to it. With several, the chooser shows each comment and its
line, up to the first 128 task comments in the selected syntax.
Choose **Task Comments in Open Editors…** in the same menu to filter TODO or
FIXME entries by comment or filename across open drafts, including unsaved
edits. Return opens the selected comment.
**Previous Text Location** takes you back.

Use **Go → Go to Matching Bracket** (`⇧⌘\`) with the caret beside a
bracket, or **Edit → Selection → Select Inside Brackets** to select its contents. Repeat the
selection command to expand to an outer pair. These commands understand code
brackets in Swift, Python, Rust, C, C++, Objective-C, JSON and JSONC.
**Highlight matching brackets** in Editor Defaults outlines both characters
when the caret is beside a recognized pair in supported code. Comments and
strings stay out of the highlight, and the outlines follow your theme.

**Edit → Selection → Expand Selection** (`⌃⇧⌘→`) grows the current selection to a word, line,
enclosing bracket, recognized scope or the whole document as appropriate.
**Shrink Selection** (`⌃⇧⌘←`) in the same submenu retraces those steps and restores the earlier
view. Typing or making a different selection starts a new sequence.

Use **Previous Text Location** (`⌃-`) and **Next Text Location** (`⌃⇧-`)
in Go to retrace Outline, Go to Line, bracket and Find in Open Editors jumps.
**Go to Last Edit** returns to the latest text change in the current editor.
Reloading the document starts a new editing location.
The trail returns to the original editor, selection and viewport. It skips
locations whose buffer has since changed or closed.

Click the line and column position in the editor footer, or choose **View →
Document Statistics…**, to check lines, words, characters, and the saved UTF-8
size of the active draft. The same popover shows counts for selected text
when you have a selection.

Use **Go → Toggle Line Bookmark** to mark the current line. **F2** and
**Shift-F2** move between marks, and **Choose Line Bookmark…** shows their
line numbers and short excerpts. Marks stay in the open editor and follow
line shifts as you type. Replacing all text, reloading or closing clears them.

The editor gutter marks unsaved additions, edits and deletions against the
last loaded or saved text. Use **F7** and **Command-F7** to move between change
groups. Click a marker or press **Option-F7** on a changed line to peek at the
saved and edited text. From there, Return opens the full comparison at that
change. Press **Option-Command-F7** or choose **Go → Go to Unsaved Change…**
to pick an addition, edit or deletion with a short preview and line ranges.
Set **Mark unsaved lines** in Editor settings to control the markers and
these quick navigation commands.

Use **Edit → Merge Conflict Markers** to move between complete conflict
blocks and keep the current section, incoming section, both, or a recorded
base. This edits one block in the buffer and supports normal text Undo.
Save the result when you're ready, then stage it in Git.

In a Git project, a file’s context menu opens its Git File History. The editor
also offers it under **File → Git** for a document opened from a known project,
even with the sidebar closed. The sidebar uses **S** for a staged change, **?**
for an untracked file and **!** for a Git conflict. The unsaved dot can appear alongside any
of those marks. Git reads the index and project ignore rules for the visible
files as you browse. Hover a row or use VoiceOver to hear what its marks mean.
Turn on **Highlight on-disk changes in Git projects** in Editor Defaults to
see **M** when a visible file’s exact bytes differ from the version in the
index. Eligible files are capped at 1 MiB each within a 4 MiB viewport check.

Use **Compare Local** in Git File History to choose On Disk, Git Index or
Unsaved Buffer as a comparison source. It can also compare a draft with the
on-disk file, or the on-disk file with the index. The viewer captures each
version when you open or refresh it. Use **Edit at Change** above a side from
an open editor, or **File → Edit at Selected Change**, to move to that change
in the live buffer. Refresh the comparison if you've since edited that buffer.
In a detailed comparison with **Show All Whitespace**, **Apply Selected
Change to Editor** brings the other side's selected lines into the open
editor as one Undoable edit. Review the new text before saving it.

From an editor in a Git project, **File → Git → Open or Compare File in Git
Worktree…** finds the same path in another existing checkout. It can open a
second editor or compare against the other checkout's file. The comparison
uses the other editor's live buffer if that file is already open. Each
checkout keeps its own branch and any unsaved edits.

To compare the current path at two Git revisions, choose **File → Git → Compare
Git Revisions** in the editor. Pick the left revision, then the right one.
Both sides show their chosen ref and exact commit. Use Git File History to
find earlier names when the file has moved.

Use Edit in Traverse for an eligible local, SFTP, SMB, ZIP or TAR text document.
TAR text editing includes plain and prepared gzip/bzip2 archives in public 0.3.0.
Documents can share native tabs or open in separate windows. Opening preferences
choose Traverse's behavior without changing macOS file associations.

Use **Editor Defaults → Editor font** to choose System Monospace, Menlo or
Monaco for source text, source previews, rendered code and text comparisons.
The font follows Interface Size.

The editor offers syntax highlighting for common code, configuration and markup
formats, including Swift, Python, JavaScript/TypeScript, Rust, Java, Kotlin,
JSON/JSONC, shell, SQL, HTML/XML, Markdown, Dockerfile, Makefile, CMake and INI. INI files and
`.editorconfig` show sections and keys in the Document Outline. Highlighting
helps you read a file without executing it.
**Edit in Traverse** uses TOML for `Pipfile`, `Cargo.lock` and `uv.lock`, and JSON
for `Pipfile.lock` and Visual Studio solution filters (`.slnf`). MSBuild
project, property, target and resource files and Visual Studio XML solutions
(`.slnx`) use the XML tools. The outline labels solution folders and project
paths, plus MSBuild targets, imports and package or project references.
Select a row to jump to the declaration in the current draft.
Xcode JSON projects (`.xcproj`), test plans (`.xctestplan`), and workspace
contents (`.xcworkspacedata`) also open explicitly in **Edit in Traverse**.
Use the JSON or XML structure view to find targets and file references in
the draft. Ordinary opening continues to use the system’s chosen app.
Kotlin source (`.kt`) and Gradle Kotlin scripts (`.kts`) open in the editor with
brace indentation, folding, and an outline of recognized functions and types.
Groovy source (`.groovy`), Groovy Gradle scripts (`.gradle`), and `Jenkinsfile`
use Groovy highlighting, indentation, folding and line comments. The outline
recognizes declarations, literal `tasks.register` and `tasks.create` names,
and literal Jenkins `stage` names. Script text remains inactive in the editor.
Scala source (`.scala`) and sbt build files (`.sbt`) open with Scala
highlighting and line comments. The outline recognizes common declarations
and folds checked brace blocks and common Scala 3 indentation blocks.
Nested comments and interpolated strings stay out of the outline. Scala XML
literals and macro quotations open as plain source when their structure
cannot be determined.
Clojure (`.clj`, `.cljs`, `.cljc`) and EDN (`.edn`) open with syntax
highlighting, semicolon comments and matching brackets. The Clojure outline
shows recognized top-level declarations. The EDN outline shows literal
top-level map keys. Tagged values and reader forms stay as source text.
RubyGems `.gemspec`, CocoaPods `.podspec`, Sorbet `.rbi`, and `Vagrantfile`
open with the Editor’s Ruby tools.
Ruby **Go → Show Call Parameters…** shows a matching bare local method
declaration for a recognizable parenthesized call. Exact keyword arguments
can highlight the matching parameter. Expanded or ambiguous arguments show
the signature without guessing a parameter. Jump to the declaration from
the same sheet. At an empty top-level call to a recognized local method,
**Edit → Fill Ruby Call Arguments…** inserts fields for required positional
and keyword arguments. Tab moves between fields, and one Undo removes the
inserted template.
Java source (`.java`) highlights text blocks, shows recognized types and methods
in the outline, and folds their bodies. Java Unicode escapes that introduce
structural characters leave the source in plain presentation.
Open `go.mod` or `go.work` to jump to Go version, dependency, replacement,
and workspace directives in **Outline**. Fold parenthesized groups to focus
on the surrounding file. Traverse works from the open text, without loading
the Go toolchain or its modules.
GraphQL documents and schemas (`.graphql`, `.gql` and `.graphqls`) show
named operations, fragments, types and directives in the outline. Use the
usual folding, brace indentation and line-comment commands in those files.
Protocol Buffers schemas (`.proto`) show messages, enums, services, RPCs and
`oneof` groups in the outline. Fold their blocks or press F12 on a recognized
name to find its declaration in the current file.
Use **Go to Protobuf Type** (Option-F12) on a type reference to jump to its
message or enum in the open draft. **Find Protobuf Type References…** shows
matching fields, maps, and RPC parameters. In a schema with imports, use an
absolute name such as `.example.Result` to check a type reference in the draft.
HCL files, including Terraform and OpenTofu configurations, show recognized
top-level blocks in the outline. Use the same folding, brace indentation and
line-comment commands. The editor treats quoted templates and heredocs as text.
Press **F12** on a `var.name`, `local.name`, or `module.name` reference to
jump to its unique declaration in the current draft. References in strings,
comments and shadowed comprehension variables stay out of this jump.
Stylesheets in CSS, SCSS and Less show recognized selectors and at-rules
in the outline. Fold these blocks or follow the current scope as you scroll.
SCSS and Less also recognize line comments and highlight interpolation
without evaluating it.
In a Dockerfile or Containerfile, the outline lists build stages by their `AS`
names or base images. Jump to a stage, fold its instructions or follow its
name while scrolling. A continued `FROM` stays together when folded.
Place the caret on a stage name or a literal use and choose **Go → Find Docker
Stage References…** to jump to matching `FROM` or `COPY --from` instructions
in the current draft. **Go to Docker Stage** follows an eligible use back to
its earlier definition.
Open `CMakeLists.txt` or a `.cmake` module to jump to named projects, functions
and macros in the outline. Fold matched function and macro bodies from the
gutter or **View → Code Folding**. **Go → Go to CMake Command Definition**
follows a direct call to a function or macro defined in the open draft.
**Find CMake Command Calls…** shows the matching call sites. Put the caret inside
an empty direct call and choose **Edit → Fill CMake Call Arguments…** to insert
fields for its declared positional parameters. Press Tab to move between fields.
Traverse matches CMake names without regard to case and uses the current draft.
In a Makefile, choose **View → Makefile Targets** to find a literal target or
search its rule header. Press Return on a result to jump back to the rule.
Use **Go to Makefile Target** on a literal prerequisite, or **Find Makefile
Dependents…** to see where a target is listed as a prerequisite. The commands
follow explicit rules in the current draft, including order-only prerequisites
and continued lines.
Traverse reads the current draft without running Make, expanding variables
or reading included files. [GNU Make rule syntax](https://www.gnu.org/software/make/manual/html_node/Rule-Syntax.html)
Open a Bazel `BUILD`, `WORKSPACE`, or `.bazel` file, or a `.bzl` or `.star`
source file, for Starlark highlighting and bracket navigation. The Outline
shows functions and top-level calls with a literal `name` argument. It reads
only the draft and leaves referenced files and build rules untouched.
In `BUILD` or `BUILD.bazel`, press F12 inside a simple quoted `:library`
label to jump to the unique call with that name in the same draft.
[Starlark language](https://bazel.build/rules/language) · [Bazel labels](https://bazel.build/concepts/labels)
Open a `justfile`, `.justfile` or `.just` file to highlight the source and
fold indented recipe bodies. **View → Justfile Recipes** finds literal
recipe headers, aliases, bindings, settings, imports and modules in the
current draft. Traverse leaves commands and referenced files untouched.
[Just Programmer's Manual](https://just.systems/man/en/grammar.html)
Open `meson.build` or a Meson options file to find literal targets, tests,
options and subproject calls in **View → Meson Structure**. Jump back to a
declaration or fold its multiline arguments in the draft.
[Meson syntax](https://mesonbuild.com/Syntax.html)

Open `build.ninja` or another `.ninja` file for syntax highlighting and an outline
of literal rules, pools, and build targets declared on one line. The editor
recognizes Ninja escapes and variables as you type. **Go to Ninja Rule** jumps
from a literal rule name in a build statement to its unique declaration.
**Find Ninja Rule Uses…** lists literal build statements in the current file.
These commands use the open draft. [Ninja manual](https://ninja-build.org/manual.html#_ninja_file_reference)

Open WebAssembly text (`.wat`) or a spec-test script (`.wast`) for syntax
highlighting, **Toggle Line Comment**, and an Outline of named modules and
their directly declared functions, types, memories, and other fields. Editing
works on the current draft without executing the module.
[WebAssembly text format](https://webassembly.github.io/spec/core/text/index.html)

Open `.wgsl` shader drafts to highlight WGSL attributes, types and numbers and
jump to module declarations in **Outline**. Multiline function and structure
bodies can fold in place. **Go → Show Call Parameters…** shows a matching
function declaration from the current draft. When Traverse cannot determine
the active argument, the sheet shows the signature alone.
[WebGPU Shading Language](https://www.w3.org/TR/2026/CRD-WGSL-20261128/#function-declaration)

Open `.tcl` scripts for highlighting of commands, variables, comments and
strings. **Outline** shows written procedures and literal namespace blocks,
and their multiline bodies can fold. Traverse reads the draft as source text
without running it. [Tcl syntax](https://www.tcl-lang.org/man/tcl9.0/TclCmd/Tcl.html)

Open Verilog and SystemVerilog source and headers (`.v`, `.vh`, `.sv`, `.svh`)
for hardware literals, directives and comment highlighting. **Outline** and
folding show written modules, interfaces, packages, classes, functions and
tasks. Traverse displays the source without expanding macros or running a compiler.
Open `.vhdl` for VHDL highlighting, Toggle Line Comment, and **Outline** links
to named entities, architectures, configurations, packages, functions and
procedures. **Go → Find VHDL Declaration** matches the name at the insertion
point in the current draft. Choose a match when several declarations have
that name. `.vhd` retains its disk-image commands. [GHDL file types and example](https://ghdl.github.io/ghdl/quick_start/simulation/hello/index.html).

Open a `.kdl` draft for KDL syntax highlighting, child-block folding and
**View → KDL Structure**. The structure lists active nodes and links directly
to their names. Nodes and blocks disabled with slashdash stay out of the list.
[KDL 2 specification](https://kdl.dev/spec/)
Open a Godot GDScript (`.gd`) file for syntax highlighting, an outline of
classes, signals and functions, and folding of indented class and function
bodies. **Find Name in Code…** skips comments and literals. The Editor can
insert class and function templates. Smart Return indents standard block
headers, typed or initialized property declarations, and `get:` or `set(value):`
accessor bodies.
[Godot GDScript reference](https://docs.godotengine.org/en/stable/tutorials/scripting/gdscript/gdscript_basics.html)
In a Lua draft, fold the body of a named multiline function with the gutter
or **View → Code Folding**. The parameters and the closing `end` remain
visible when the body folds. The Outline also lists local functions and
named table methods. **Insert Code Snippet…** fills a local function, loop
or conditional with an editable first field. With code indentation enabled,
Return indents the body after standard block keywords or a named function
header. [Lua function syntax](https://www.lua.org/manual/5.4/manual.html#3.4.11)
Xcode build configuration files (`.xcconfig`) show their settings in the
outline, including any SDK, architecture or configuration condition on each
assignment. Includes and references display as source text.
Choose **Edit in Traverse** to open an Xcode string catalog (`.xcstrings`)
with JSON tools, an Xcode scheme (`.xcscheme`) with XML tools, or a VS Code
workspace (`.code-workspace`) with JSONC tools. Open keeps the macOS default
app for these files unless you choose a different app in Editor Settings.
In an open `.xcstrings` draft, **View → Review String Catalog…** shows the
stored translations and states, including plural, device and substitution
variants. Filter by key, language code, state, variant or translation text.
Press Return to jump to the selected translation or variant in the JSON.
Search for `format argument` to find missing, added or differently typed
arguments where both the source language and translation store a simple
format string. Positional arguments can appear in a different order.
The comparison covers directly stored text. The variant review shows
plural, device and named substitutions.
For quoted UTF-8 `.strings` localization files, **Edit in Traverse** highlights
keys, values, and comments. **View → Strings Table** lets you filter the
entries and jump to the draft. **Edit → Check Strings Structure** points to
the first incomplete entry. Values are shown as written, including escapes.

Find and Replace work in the current document. Select a block and choose
**Edit → Search Scope → Find in Selection…** (`⌥⌘L`) to search or replace within that block.
The scope follows replacements made from Find. After another edit or Undo,
select the text again or turn off **Find in Selection** in the Find options.
Each side of a text diff keeps its own search and selection scope.

In an editable document, **Edit → Selection → Select Next Occurrence** (`⌘D`) selects the
word at the caret or adds the next separate, case-sensitive match. Choose
**Replace Selected Occurrences…** (`⌥⌘D`) in the same submenu to replace those selections
in one Undo step. An empty replacement removes the selected text. Escape
returns to a single selection.

Inside a recognized Swift, Python, Go, JavaScript, TypeScript, Kotlin, Lua, C or C++ function, **Edit → Selection → Select Matching Names in Scope**
selects every exact spelling of the name at the caret when there are at most
64 matches. It skips comments, strings, regular-expression literals and separately recognized nested
declarations. Matching names can refer to different declarations. Review the
selected ranges before using **Replace Selected Occurrences…**.
In C and C++, the command is unavailable across preprocessor boundaries or
when a C++ lambda makes the matching scope ambiguous.
In Kotlin, it works in recognized brace-delimited functions and skips string
templates. The command is unavailable when a nested declaration lacks a checked scope.
In Lua, it works in recognized multiline functions and methods. Unchecked
anonymous functions make the surrounding scope unavailable. **Go → Find Code
Name in Open Editors…** also includes open Dart and Lua drafts. It skips Lua
long strings and Dart string interpolation as part of the enclosing literal.

With the replacement field open, click **Preview** or choose **Edit →
Replacements → Preview Replacements…** to see the proposed result side by side.
Use **Replace All** in the editor when you want to make the changes.

Choose **Edit → Replacements → Replace Occurrences in File…** to start a replacement with
the word at the caret or a short one-line selection. Find matches case and
uses whole words for a word seed. Enter the replacement and use the usual
Find controls to review and replace the matches. One Undo reverses Replace All.

Use **Edit → Search Scope → Find in Current Scope…** from a recognized function, heading or
JSON object or array property to search just that part of the open file. The
Find bar shows the scope. After editing, choose it again to check the new
boundaries, or use **Search Whole Document** in the Find options.

**Find in Open Editors** searches text already open in Traverse, including
inactive tabs and read-only views. Results jump to the matching document and
text.

Indentation, line comments, Surround Selection, selected-line sorting and explicit
trailing-whitespace removal use normal text Undo. JSON/JSONC formatting keeps
key order and original token spellings; JSONC retains supported comments.
JSON bracket completion and block indentation have separate opt-outs.

Use **Edit → Lines → Remove Duplicate Lines** to keep the first occurrence
of each exact line in the selected block. The other lines keep their order,
including case, spacing and Unicode spelling. One Undo restores the block.

**Match existing file indentation** uses a clear style from the opened file.
The editor footer shows the current tab or space setting. Click it or use
**Edit → Lines** to change the style for this editor. Choose **Use Editor
Settings** to return to your usual behavior. These choices affect new typing
and formatting commands. Existing text stays as written.

The local Editor reads UTF-8 and BOM-marked UTF-16 or UTF-32. The footer
shows the encoding and line endings. Click it or choose **Edit → Lines →
Line Endings** to switch between LF and CRLF. The selection and visible text
stay in place. Undo restores the previous setting. Save and Save As keep the
original encoding and byte order mark.
XML syntax checks, element paths and property-list structure also use the
draft’s encoding. An XML encoding declaration must match the draft.

Return also indents brace blocks in Swift, Rust, JavaScript, TypeScript, C,
C++, Objective-C, Objective-C++, Go, Java, Kotlin, GraphQL, CSS, SCSS and Less, plus Python suite
headers. It uses your indent settings and has its own switch under
**Settings → Editor**.
In YAML, Return indents recognized mapping and block scalar headers with
spaces, including headers with a recognized anchor. An explicit scalar
indentation indicator such as `|2` sets the content indent. At the end of a
plain list item, Return starts the next item.
After a simple inline mapping, it lines up the next key with the first.
Press Return on an empty list marker to remove it.
In XML, Return between matching empty tags adds an indented line and moves
the closing tag to its own line. Undo restores the original spacing.
In HTML, the same shortcut works between explicit empty block tags such as
\`<div>\` and \`<section>\` when the opening tag starts the line.
At the end of a Markdown list item, Return starts the next bullet, number
or unchecked task. Press Return again on that empty item to leave the list.
At the end of a Swift or Rust documentation comment, Return continues the
marker and indentation. Press Return on an empty marker to leave the comment.
Use **Continue blocks, lists and doc comments on Return** in Editor Defaults
to turn off this typing assistance. Fenced code keeps ordinary line breaks.
Turn on **Complete code brackets** in Editor Defaults to pair `()`, `[]`,
and `{}` in recognized code in those languages. Typing a closer the editor
inserted moves past it. Backspace between an empty pair removes it in one Undo.
Typing inside comments and strings stays literal.
Turn on **Complete JSON quotes** to pair double quotes in JSON or JSONC.
Typing a closing quote steps past one Traverse just inserted. Escaped quotes
stay part of the string, and Backspace removes an empty pair in one Undo.

Click the arrow beside a multiline block or choose **View → Code Folding**.
Fold balanced braces and brackets in supported languages, recognized Python
classes and functions, Markdown headings and fenced code, INI or TOML sections,
and recognized YAML block mappings and multiline values. Markdown code folds
keep the opening and closing fences visible. `.gitconfig` and `.gitmodules` use
INI syntax in the editor and text comparisons. `.mdown` and `.mkd` use Markdown,
`.mk` and `.mak` use Makefile syntax, and `.webmanifest` uses JSON.

In a `.gitignore` draft, **View → Git Ignore Rules** shows patterns in file
order. It distinguishes a leading `!` from an escaped literal. Filter for a
pattern and press Return to jump to the line you'll edit. The view reads only
the open draft. Git applies the rules when it checks a path.
[Git ignore pattern reference](https://git-scm.com/docs/gitignore#_pattern_format)

In `.gitattributes`, **View → Git Attributes Rules** shows each path pattern,
macro and attribute list as written. Find a pattern or a value such as `eol=lf`,
then press Return to jump to its line. Git resolves the effective attributes
when it checks a path. [Git attributes reference](https://git-scm.com/docs/gitattributes)

Open a `.sql` file and choose **Go → Outline** to jump to common `CREATE`
definitions, including tables, views, indexes and routines. The editor keeps
quoted names as written and skips SQL inside strings and comments.
**Go → SQL Statements…** lists commands in the current draft. Filter by the
first line and press Return to select a complete statement. The picker
recognizes standard quotes, PostgreSQL dollar quotes and nested comments.
Drafts with client directives or unsupported procedural blocks may be
unavailable in this view. [PostgreSQL lexical rules](https://www.postgresql.org/docs/current/sql-syntax-lexical.html)
Use **Edit in Traverse** to open GeoJSON as JSON. Ordinary Open follows your
macOS app setting. That same command and the Preview pane use XML syntax for
SVG, XHTML, KML and GPX maps, RSS and Atom feeds, XML property lists,
entitlements, privacy manifests, strings dictionaries and Interface Builder documents.
Ordinary Open follows the macOS default for these files unless you choose
another app in Editor Settings. The XML outline lists their tags. In a regular
XML draft, **View → XML Element Structure** shows nested tags and a short
excerpt of their attributes. Filter for a tag or attribute value, then press
Return to jump to the element in the editor. The structure reads the draft as
source and leaves external references as text. Folding a paired
multiline element keeps both its opening and closing tags visible. Use
**Go → Go to Matching Tag** inside either tag to move to its partner.
In a valid XML draft, choose **Edit → Copy Element XPath** to copy the path
of the element at the caret. The same command is available on a selected row
in XML Element Structure. Paste that path into **Go → Go to Element
XPath…** to jump to its opening tag in the current draft.
Use **Go to Element ID…** to find a literal `id` or `xml:id` in XML or SVG.
Place the caret in an `href="#id"` or a supported SVG attribute such as
`fill="url(#id)"` and choose **Go to Referenced XML Element**. From the ID
itself, **Find References to XML ID…** lists matching uses in the draft.
These actions work on literal values in the current document.
With the caret or selection in either tag, choose **Edit → Rename XML
Element…** to change both names in one edit. Any namespace prefix, attributes
and nested elements stay in place, and one Undo restores both names.
**Edit → Check XML Tags** reviews the opening and closing tags. It jumps
to the first mismatch it finds. When an element is missing its closing tag
at the end of the draft, use **Insert Missing XML End Tag** or the issue’s
**Fix** button. One Undo restores your original draft. Use **Check** in the
toolbar or **Edit → Check XML Syntax**
for mistakes such as unquoted attribute values and extra root elements. It checks the
open UTF-8 text for XML syntax. Use the tag check for documents that declare
a document type. Neither check loads schemas or external resources.
For XML property lists, the toolbar's **Check** button checks the wrapper and
values. **Edit → Check Property List** does the same thing. Both accept the standard Apple declaration without
fetching its DTD. A repeated key is flagged within its own dictionary.
**View → Property List Structure** shows a nested list of keys and value types
for an XML property list. Expand or collapse its branches with the disclosure
arrows. Values keep their source spelling, and Return or **Go to Source**
takes you to the selected key or array item. For a Boolean, right-click its
row and choose **Set to True** or **Set to False**. **Edit → Toggle Property
List Boolean** does the same for the selected Structure row. One Undo
restores the exact XML spelling around the value.
Use the filter to find keys or values within the structure.
Find and Go to Line open a fold
when their destination is inside it. A fold only
changes what you see. Copy, Save, and Undo still work on the full document.
Use **View → Code Folding → Fold Top-Level Blocks** to see the outer
structure at once. **Unfold All Blocks** restores the full view.
Editing opens the folds so you can see the current structure. The scope label
beside the file path takes you back to the visible block.
Use the chevron beside that label or **View → Code Folding → Fold Visible
Block** to fold a visible block while its opening is above the viewport.
Option-click that label or use **Go → Choose Visible Scope…** to jump to a
parent block when scopes are nested.

While you edit JSON or JSON with Comments, the editor underlines the first
syntax issue in documents up to 128 KiB. JSON Lines also shows issues in
separate records within that limit. Click the issue label in the footer or
choose **Go → Next Issue** (F8) to jump to it. Use **Show issues while editing**
in the editor settings to control automatic underlines.
For several findings, click the issue count to reopen the list, or use F8 and
Shift-F8 to move forward and back through them.

For JSON and JSONC, use **Format** in the editor toolbar to indent the draft,
or **Check** to find syntax problems in drafts up to 1 MiB. The same commands
are in **Edit → JSON**. The editor moves to a single issue directly.
For several findings, choose one in the list to move to its line and column.
The check leaves the draft and its Undo history intact.
JSON5 has its own syntax mode and **Check JSON5 Syntax**. The outline lists
quoted and bare property names, and quote pairing covers single quotes when
enabled. The check uses macOS’s JSON5 parser and keeps the draft intact.
The editor uses JSONC for `tsconfig.json` and `jsconfig.json`, and JSON5 for
`.babelrc`, `.babelrc.json`, and `babel.config.json`.
Go to or copy a JSON Pointer and follow local `$ref` links in the draft.
Pointer navigation refuses repeated member names.
Use **Indent JSON as Written** to lay out an unfinished document and see
where it needs repair. Recognizable properties and array items get their own
lines even when a comma is missing. The formatter preserves the tokens you
typed, and Undo restores the original layout.
When one punctuation change can fix the whole draft, **Fix and Format JSON**
applies that change and indents the result in one Undo step. It retains JSONC
comments and the spelling of numbers and strings.
Place the caret inside a complete object or array and choose **Format JSON
Block** to format just that block, even while the surrounding draft is unfinished.
If Format finds broken syntax, it highlights the problem and keeps your draft.
**Check JSON Block** checks that same range and moves directly to a syntax
issue without changing the draft.
Use **Format JSON and Save** to indent a complete JSON or JSONC draft and save
it in one action. A syntax issue stops this command before Save. Normal Save
still writes the text you entered. The editor’s Undo restores the formatting
of the draft, and file Undo reviews the saved change separately.
Use **Move JSON Item Up** or **Move JSON Item Down** in the JSON menu to
reorder a property or array item. Your selection follows the item, and one
Undo restores the original order. If a JSONC comment sits between members,
review where it belongs before moving them.
Choose **Sort JSON Object Keys** with the caret inside an object to order its
properties by the decoded key. Nested objects and arrays retain their own
ordering. The edit keeps each property's original text and can be undone.
Comments between properties need review before sorting a JSONC object.
In strict JSON, **Remove Trailing Comma** removes the marked comma when
that single edit passes the full document check. Undo restores it.
Choose **View → JSON Structure** or **JSONC Structure** (`⇧⌘V`) to read
the current draft as a nested list of properties and array items. Use the
disclosure arrows to get branches out of your way while you edit.
Use **View → Structure Branches** to expand or collapse the whole outline. Select a
row and press Return or choose **Go to Source** to jump to its exact place,
even when several properties share one line. **Show in Preview** opens the
branch that contains the editor’s caret. The structure keeps source order
and number spelling and shows a bounded prefix for large drafts.
With focus in the structure, press **⌘F** to filter its keys and shown values.
Matches use the editor's **Find highlight** color. Clear the filter to return
to the branches you had opened.
When **Show unsaved line changes** is on, a dot marks rows from source lines
you changed or inserted since the last save. Choose **Changed lines** in the
Structure filter to show those rows with their parent branches. You can still
search their keys and values. To review removed lines, use **Compare Changes**.
If the draft needs a syntax fix, Structure shows the issue and the keys it
recognizes. You can still find them and jump back to the text. Pointer and
property actions return once the full structure is available.
To rename a key in a JSON or JSONC draft, select its row and choose **Edit →
JSON → Rename JSON Property…**. You can also right-click the row. Traverse
checks for an existing key in the same object. If the draft contains checked
JSON Pointer references to the selected value or its children, select
**Update references in this draft** to change those $ref values with the
property name. The option is available for up to 128 references in a single
document scope. Undo restores the original property and references together.
**TOML Structure** uses the same controls for tables and property values. It
shows the values as source excerpts and keeps repeated table headers in order.
In a lockfile such as `Cargo.lock` or `uv.lock`, a `[[package]]` heading shows
its literal name and version in Structure and in the searchable outline.
In `Cargo.toml`, place the caret in a local feature name inside an array in
`[features]` and use **Go → Go to Referenced Cargo Feature** to find its
declaration in the current draft.
**Check TOML Structure** jumps to a missing value or unmatched bracket or
brace. The same issue can appear as you type when live syntax checks are on.
Use **Go → Go to TOML Key Path…** to find a key or table explicitly written in
the draft. Enter a dotted path such as `server.port` or paste the result of
**Copy TOML Key Path**. Quotes can distinguish a key containing a dot. These
commands include nested inline tables. For arrays, the path refers to the
array key itself.
In the source editor, place the caret in the last part of a value key and use
**Edit → Rename TOML Key…**. The command changes that key spelling, preserves
its value and surrounding text, and refuses names already used at that path.
**INI Structure** works the same way for section headers and assignments,
including `.editorconfig` and familiar Git configuration drafts. It shows
the text from the open file, with navigation back to each assignment.
**Java Properties Structure** brings the same search and navigation to UTF-8
`.properties` files. It keeps authored escapes and treats a continued
property as one row. In the editor, fold a continued property at its first
line. The Structure view can jump to a malformed Unicode escape at the
original backslash. This view reads the draft without loading Java settings.
**YAML Block Structure** groups mapping keys and sequence items by indentation,
including sequences aligned with their parent key. Separate YAML documents
have their own headings. Filter by a key or a shown value, then press Return
to jump to its source. Flow values, tags and aliases appear as written. In the
editor, place the caret on a recognized alias such as `*defaults` and press F12
or use **Go → Go to YAML Anchor**. It jumps to the closest earlier anchor
with that name in the same YAML document. Navigation leaves source values intact.
Place the caret on an anchor or alias and use **Go → Find YAML Aliases…**
(Shift–F12) to see the references for that anchor. Each result jumps to its
source line. If the anchor name is reused, the list follows the definition you
selected.
**Go → Review YAML Anchors…** lists recognized definitions and their alias
counts. **Edit → Check YAML References** visits the first unresolved alias when
Traverse can check the reference syntax. Unrecognized reference syntax is
reported as partial coverage.
**Edit → Check Repeated YAML Block Keys** reports repeated simple keys within
the same block mapping in the open draft. Each result can jump to the first
key. It checks literal spellings and reports partial coverage when it cannot
check keys in flow mappings or complex YAML syntax.
Use **Edit → Rename YAML Anchor…** from an anchor or alias to change that
definition and its checked aliases in one Undo step. The name must be unused
in that YAML document. Traverse asks you to edit manually when it can’t check
all the references needed for the rename.
In a Task v3 `Taskfile.yml`, `Taskfile.yaml` or `.dist` variant, use
**Go → Review Taskfile Tasks…** to filter task definitions in the open draft.
**Go to Task Definition** and **Find Task Calls…** link literal names in
dependencies and `task:` calls to definitions in that draft. Traverse reads
the source without running tasks or following includes.
In a local `.github/workflows` YAML file, use **Go → Go to Workflow Job** on a
literal `needs` entry. **Find Dependent Jobs…** shows direct `needs` references
to a declared job in the open draft. Traverse reads literal inline lists,
indented lists, and single names without evaluating expressions or running a
workflow.
Use **Go → Go to JSON Pointer…** to jump to a value in a complete JSON or
JSONC document. Enter `/services/0/name` or paste a fragment such as
`#/services/0/name`. The editor opens the fold around
that value when needed, and **Previous Text Location** returns to your prior
spot. Use **Edit → JSON → Copy JSON Pointer** to copy the path at the caret
or the path of the value containing your selection. You can also copy the
pointer from a selected row in JSON or JSONC Structure, keeping your place in
the text.
Use **Go → Follow JSON Pointer in $ref** on a `$ref` key or value containing a
fragment such as `#/components/schemas/Service`. It goes directly to the value
in the open draft, including documents such as JSON OpenAPI definitions.
Place the caret on a value and choose **Go → Find References to JSON Value…**
to list the `$ref` fragment pointers to it in the current JSON or JSONC
draft. Choose a row to jump to its exact source range.
In a supported JSON schema, press F12 on a local `$ref` to jump to its rule.
This uses the open draft and the same pointer and anchor rules as schema checks.
For `.jsonl` and `.ndjson` documents, **Check JSON Lines** reviews each record.
Keep one JSON value on each line. Both LF and CRLF are accepted, and the last
line can end with a line break. Blank records are reported as issues. **Compact
JSON Records** removes extra spacing on the current line or within selected
records and keeps each value on its own line. If one of those records has a
syntax issue, the editor marks it and leaves the selection's text intact.
**JSON Lines Structure** displays each record with the same source navigation
as JSON Structure. A broken record shows its issue alongside the readable ones.
In source view, **Go to JSON Pointer in Record…** and **Copy Record JSON Pointer**
use the single record under the caret as the root. Syntax errors in a different
record leave the current one available for navigation. **Follow JSON Pointer
in Record** follows a literal `$ref` fragment to a value in the current record.
**Find References in JSON Record…** lists only the `$ref` fragments in that
record that point to the selected value.
**Check Against JSON Schema…** accepts a local UTF-8 draft 2020-12 schema and
checks types, required and additional properties, array items and tuples,
enum and const values, numeric bounds and basic length/count limits. It also
supports combining rules with `allOf`, `anyOf`, `oneOf` and `not`, or choosing
a rule with `if`, `then` and `else`. Use `dependentRequired` or `dependentSchemas`
for rules triggered by a property, `propertyNames` to check names, and `contains`
with `minContains` or `maxContains` to count matching array items. Use
`uniqueItems` to flag repeated values, including objects with the same properties
in a different order. Numeric comparisons retain decimal precision.
`multipleOf` accepts positive divisors with up to 18 significant digits.
References can point to rules within the same file by JSON Pointer or named
`$anchor`. A `format` value such as `uuid` can appear as a completion hint.
The check treats those names as annotations.
If a schema uses other rules or external references, the check explains why it
cannot complete. Documents up to 1 MiB and schemas up to 256 KiB are supported.

Use **Complete from JSON Schema…** (F5) inside a property name or before an
object's closing brace. Traverse suggests unused properties for that object
and puts required ones first, including dependencies of keys already present.
Required names can be suggested even when they have no individual property rule.
Traverse shows declared types and descriptions where available. Use the
filter in a longer list to find a property or value. Completing an
existing property keeps its value. A new property starts with a checked scalar
default if the schema supplies one. Turn off **Use declared defaults** for
the usual `null` placeholder. Traverse selects either value so you can type over
it or press F5 again to see declared choices and examples. Completion combines
`allOf` rules, local references and schemas triggered by the keys in this object.
When an `if` rule tests other properties whose values are already present,
completion can suggest properties and values from the matching branch.
For scalar values, it also checks candidates declared in `anyOf` and `oneOf`
or conditional branches against the complete rule for the value.
In arrays marked `uniqueItems`, Traverse skips choices already present in another item.
You can also select an existing scalar or start typing to narrow the list.
The selected schema stays in memory for this editor. Open **Schema** in the
footer to see its name, check again, choose another schema or clear the
selection. Choose **Schema Details** with the caret in a property or value to
see its JSON Pointer and any supported description, type, default or
deprecation notice. Move the caret to dismiss the details. In a local editor,
the chooser starts beside the file you're editing.
For drafts up to 128 KiB,
the editor can show its findings as you type. **Check Against Current JSON
Schema** runs the full check on demand. **Forget Local JSON Schema** clears
the selection. Traverse uses the local schema you chose and makes no network
requests for schema references.

If a local JSON or JSON with Comments file has a top-level `$schema` field,
open **Schema → Check Referenced Local Schema** to use it directly. Enter a
relative `.json` path in the field, such as
`"./schemas/settings.schema.json"`. Traverse looks inside the open file's
folder and keeps the checked schema in the editor. Run the command again if
the schema changes on disk.

Click the JSON issue in the footer to move to it. When a punctuation fix is
available at the caret, click **Fix**. You can also choose **Edit → JSON → Repair
Missing Delimiter**. Traverse applies the single change if the whole draft
then parses. The edit uses normal Undo.

Go files show types, functions and receiver methods in Document Outline and
project declaration search. Structure also shows build constraints written
at the top of the file and `//go:embed` directives on standalone variables.
Go's raw strings and rune literals stay separate from code when the editor
highlights text and matches brackets.

Open a legacy `project.pbxproj` in the editor to see its Xcode targets and
build configurations in the Outline or Structure view. Select a row to jump
to its location. Xcode remains the default app for opening the project.

Enable **Suggest local names inline** in **Editor Defaults** to preview a
single matching declaration from the current file. Type at least three
characters of a name at the end of a line. Press Tab to accept a visible
suggestion or Escape to dismiss it. Use F5 for Unicode names or when more than
one declaration matches.

From a blank code line, choose **Edit → Lines → Insert Code Snippet…**
(`⌥⌘I`) for an if statement, loop or function. The templates follow the
editor's current indentation and select the first field for typing. A
single Undo removes the insertion. Built-in snippets are available in
Swift, Rust, Go, JavaScript, TypeScript and Python. Python also offers class
and async-function snippets.

Place the caret inside an empty call such as `prepare()` and choose
**Edit → Fill Call Arguments…** for the language you’re editing. Traverse
offers this command for Swift, Python, Kotlin, Dart, Go, Rust, Zig, Java, C#,
JavaScript, TypeScript, PHP, R, Julia, C, C++, Objective-C and Objective-C++.
Choose the declaration from the current draft to insert placeholders for
recognized required arguments. Swift also fills an explicit initializer in
one plain class or struct declared earlier in the draft. It preserves
argument labels and leaves declared defaults available.
For C-family drafts, choose a direct call to a
single free function defined earlier in the file. The editor fills simple named
parameters and leaves trailing defaults and variadic arguments for the caller.
Kotlin inserts named fields for one recognized
top-level function, leaving defaults and varargs for the caller to supply if
needed. Dart inserts positional and required named fields for one recognized
top-level function and leaves optional values blank. Python respects positional-only and
keyword-only arguments in local functions and recognized `self` or `cls`
methods. A direct top-level call to a simple class declared earlier in the
draft also offers its checked `__init__` arguments. Calling a plain
`@classmethod` on that class offers its remaining arguments after `cls`.
A plain `@staticmethod` keeps all its declared arguments.
Go uses named required parameters of one matching top-level function or a
method called through its explicit receiver on a plain struct in the same
file. Groups such as `left, right int` fill both names. A direct call to a
recognized local generic function shows its constraints and fills the
required runtime arguments. Rust uses plain named
parameters of a matching local function, including `mut` bindings. For a
plain Python class in the current draft, an earlier direct module-level
assignment such as `report = Report()` can provide the signature and
required arguments for a selected `report.render()` call. Zig fills
named parameters from a recognized file-level function or a qualified call
such as `Codec.pack()` on a plain struct declared in the same draft. The call
must be inside a checked function or test. Java
uses a single recognized same-class method with named parameters, and
leaves trailing varargs optional. C# inserts named fields for one recognized
method in the caller’s type, preserving `ref` and `out` and skipping optional
and `params` arguments. It can also fill an explicit `new Type(…)` call
with one public constructor on a checked class or struct in the same draft.
**Show Call Parameters** lists recognized same-type overloads for review.
JavaScript and TypeScript use one
recognized top-level function or a direct constructor of a recognized class in
the current draft. They omit trailing default and rest
arguments, and keep the positions of earlier defaults. Type
over each placeholder. Use Tab to advance, Shift-Tab to go back, or Escape to
stop moving through the arguments. The insertion is a single Undo.

**File → Compare → Compare Changes** shows the last loaded or saved text beside a captured current
buffer. Refreshing that comparison does not reread the file or server. It is a
review, with no merge or Save action of its own.

When you return to a local editor, Traverse checks the saved file's metadata.
If it changed or the file is unavailable, the editor tells you and keeps your draft.
Choose **Compare with Disk** in the notice to review the change before deciding
whether to **Reload**. The same comparison is under **File → Compare**. Refresh
in that window reads the file and captures
the editor again. The comparison keeps your draft and Save baseline in place.

Choose **File → Compare → Compare with Open Editor** to compare the current editor with
another open tab or window. Type its name or location and press Return. The
comparison includes any unsaved text from both editors. **Refresh Current
Buffers** captures their current text again, or keeps the earlier snapshot
available if an editor closes.

Choose **File → Compare → Compare with Clipboard** to review copied plain
text beside the current selection, or the whole editor buffer if no text is
selected. It captures both sides when you choose the command. Choose it again
after copying something new.

Changed lines are marked with a plus or minus. Within a change, stronger color
marks the exact text that changed when Traverse can pair the two lines.

For a single reading column, choose **View → Unified Diff**. It keeps the
original line numbers for each version and folds long stretches of shared text.
Select a fold and press Return or Space to open it, or use **Show All Unchanged
Lines** in View. Find can open a folded
match and restore its exact selection when you return to Split Diff. Use
Split Diff for grouped changes, whitespace filters or applying an editor change.
Use **Edit → Copy Unified Diff** to share the current file’s exact text
changes with surrounding lines. It uses Before and After labels, without
including file paths. Choose exact whitespace to make this command available.
`⌃G` opens **Go to Line**. Choose Before or After with the arrow keys and
enter a line or `line:column` to jump to that version's original location.

### Saving and saved versions

Local Save, Save As and eligible saved-version Undo use the operation history.
Remote Save stays bound to the connection and original selected file. If the
server file has changed, Save can refuse while retaining your edited text for
review or a local copy. An interrupted write can need review of saved and unsent
versions; it is not automatically retried.

ZIP text Save goes through the archive's Original Update review. Save ZIP Copy
creates a separate archive; Save a Text Copy exports the draft independently.
Changed-source refusal keeps the draft available. ZIP editing has a smaller
text-size bound than ordinary local documents.

In the local editor's **Saved Versions**, select a change and its Save or Undo
attempt, then choose **Compare Versions…**. The read-only diff uses the two
retained versions for that attempt. Close it to return to the same saved change.
In a supported Git project, **Compare with Git Revision…** pairs a retained
version with a chosen branch, tag or commit. Use the two choices in the picker
to decide which side of that Save or Undo to review.
Version retention is bounded, and full or uncertain storage can pause further work.

## SFTP and SMB

Connect to a server and browse it in an ordinary pane. Properties shows observed
connection/item details; current-folder Find filters the retained directory
catalog. Supported actions include file/folder Rename, same-server moves,
Copy/Duplicate and file, group or folder transfers, according to the protocol
and operation. A remote account's permissions still govern each request.

On a supported SFTP connection, **Check Space** in the status bar shows the
server-reported space available on the current folder's filesystem. Move to
another folder to check its space separately.
On supported SMB connections, **Check Space** reports what the connected
account can see at the share root. Quotas can affect this number. The check
uses the current connection and is available after its folder listing completes.

Remember a server, then click its entry in the sidebar or This Mac to open it
with retained settings. Reconnect uses the saved endpoint and available sign-in
choices; missing credentials, expired certificates and changed identity require
attention. Restoring a workspace does not silently connect, retry a dropped
connection or resume an earlier transfer.

Saved connection settings and saved passwords are separate choices. Where
Remember is offered for credentials, the macOS Keychain holds them. For SFTP,
select the key and optional OpenSSH user certificate explicitly. A remembered
certificate reference can reread a renewed certificate on reconnect. Company
sign-in tools, VPN requirements and issuance of that certificate remain outside
Traverse; the server must offer SFTP.

Transfers keep their own destination, conflicts and result. Upload, download,
server-side move and remote text Save are separate actions with distinct limits.
A server or destination becoming unavailable can leave a partial result that
needs review. Remote-to-Finder file promises are not currently an advertised
workflow. Use the supported pane or explicit transfer destination instead.

## Search and private names

Filter Loaded Items narrows a listing as you type. Search Folder and Search This
Mac use their explicit filename/metadata scope; local indexed search depends on
macOS's index and access. A server's current-folder Find is not a recursive remote
search, and finding a filename grants no extra permission to open it.
Select one result or several results from the same folder and choose **Open
Containing Folder** to browse their parent with the matching items selected.
Open a recognized cloud folder and use **Search Folder** to find file names in
that folder and its available subfolders. Online-only files can appear by name.
Open a result marked online only to see its download options in Preview. The
status below the list shows when online-only folders were left unchecked.

Private names and labels help you keep your own descriptions of remembered
items. They stay separate from the on-disk filename and can be forgotten through
the app's controls. This is local metadata, without file-content indexing or
cloud inference. See [Privacy](../../PRIVACY.md) for retained-data behavior.
The direct edition checks a saved location against the file and current
filesystem permissions each time it opens. Saving a location adds no access
of its own.

## Storage analysis

Right-click a local folder or drive in the sidebar and choose **Analyze
Storage…** to analyze that location directly.
Storage Analysis opens in **Overview**. It shows available filesystem capacity
when macOS reports it and starts with a breakdown by file type. Choose
**Purpose** to see totals by recognized folder layout. Choose **Largest
Files in This Folder** on a recorded location to rank all its files from
the existing analysis.
Choose **Map** to compare groups by rectangle area, or **Ring** to see the same
sizes as segments. The list includes groups whose sizes were unavailable.
After a complete **Refresh** that uses the previous scan for the same folder,
Overview can show the change in measured file size and count. Switch between
logical and allocated size when both scans measured the selected metric.
Choose **Increases** or **Decreases** to rank growth or reductions separately.
The two rankings use the same recorded observations, including changes
that fell below the combined ranking. The summary totals still show the
whole comparison.
The comparison shows the file types whose measured sizes changed most and
the largest changes to files directly inside the scanned folder. Click a
file still present in the current scan to show its checked location in
Explorer, or right-click for Properties and Copy Path.
**Show Changes** on an eligible top-level folder compares its immediate
files and subfolders from both saved observations. The largest observed
changes open directly below the folder, including added and removed names.
Expand the list for up to 32 recorded changes without running a scan.
Click a changed subfolder to see its largest files from the new scan.
When recorded additions, removals or size changes cancel out, Overview can
show them under **Changes inside folders of the same size**. This comparison
checks a small selection of top-level folders from the saved observations.
Use **Largest Files** to rank files across the whole analysis. Choose a file type
to find its largest items. **Largest by Type** in the Overview opens the same
ranking directly from the File Types chart without browsing through folders.
If the stored result stays busy, use **Try Again** to reopen the same page
with its current filters. This uses the recorded scan.
The ranking shows what share of the recorded size its visible files represent.
Its map places any remaining measured files in a single area for context.
Use **Filter by Extension…** in the ranking’s type menu to find files ending
in a suffix such as `.mov` or `.zip`. It uses the existing scan and respects
the current folder scope. Combine one file type or extension with a filename
and minimum size. Clear each filter separately or use **Clear All Filters**.
Right-click a ranked file to filter by its extension in one step. For
example, **Largest .mov Files** ranks the recorded movies in the current scope.
**Largest Files in Containing Folder** narrows the ranking to that file’s
recorded folder while keeping the current size metric and filter.
Use **Filter by Filename…** to rank the recorded files whose names contain
the entered text, ignoring case. It reuses the scan and the current folder
scope. The search text stays in the current view and is not saved with the
analysis.
**Minimum Size** ranks files at or above a threshold in the selected Logical
or Allocated column. Choose a preset or enter a custom size such as 1.5 GB
or 2 GiB. The minimum combines with the active file type, extension, or
filename filter. **No Minimum** keeps the other filters.
Files with unavailable sizes are reported separately.
Choose **Extension Breakdown…** in the same menu to compare up to 16 suffixes
by recorded size, with totals for other and unclassified extensions. Select a
suffix to rank its files, or choose **No supported extension** to rank the
unclassified group. The breakdown counts observed names and can count
the same hard-linked file more than once.
In **Largest Folders**, the same filter ranks folders by the recorded names
with no supported suffix. It works in **Direct Files** and **Top Level**
when the saved scan includes this breakdown.
**File Type Breakdown…** groups all recorded files in the current scope into
categories such as Images, Archives and Documents. Select a category to
see its largest measured files without rescanning.
**Size Breakdown…** shows how many files and recorded bytes fall into each
size band for the current logical or allocated metric. It respects the active
type or extension, filename and minimum-size filters. Matching files with
unknown sizes are listed separately. Select a band to open its Largest Files
ranking with those filters. The same breakdown is available from
ranked folders, with direct-files scope when selected.
When several groups account for measured space, breakdowns show their
shares in a ring. Click a segment or its row to open the Largest Files filter.
Breakdown and folder ranking bars show each row’s share of the recorded size
in that report. Files without a measured size remain in the name counts.
**Copy Breakdown** copies the displayed groups, counts, recorded bytes and
scope as text from the saved analysis.
In **Change Since Previous Scan**, choose **Copy Changes** to copy the recorded
diff for the visible size metric and direction. It includes the visible rows
from an expanded folder and does not start another scan.
When more than 32 measured files match, choose **Show 128** to see more of
the same ranking. **Show 32** returns to its first page while retaining
the folder, size metric, and filter.
**Copy File Ranking** copies the displayed files, relative recorded names,
measured bytes and active filters as text without starting another scan.
Size Map still puts the first 32 files in individual tiles and groups the
remaining measured files.
Choose **Largest Folders** to see which top-level branches account for
the most space. Switch to **Direct Files** to compare the files immediately
inside each measured folder. Both views offer logical and allocated sizes.
Choose **Show 48** to expand Direct Files past the first 12 folders.
Use **File Type** to rank folders by one category, such as Video or Archives.
Choose **Filter by Extension…** from that menu to rank folders by one suffix,
such as `.mov`. Switch between **Top Level** and **Direct Files** to compare
whole branches with their immediate files using the same extension. Opening
a ranked folder keeps that scope and extension in the file list.
**Copy Folder Ranking** copies the displayed rows, measured bytes, and file counts as text
using relative folder names. The current scope and size metric are included.
Click a ranked folder to see matching files within the same scope and metric.
**Size Map** shows the same measured sizes as proportional areas. It keeps
the combined smaller entries visible without listing them individually.
Select a folder in **Top Level** to rank its entire branch, or in **Direct
Files** to rank the files immediately inside it. In **Top Level**, click
**Files directly in this folder** to rank just those files using the same
type or extension and size metric. The matching tile does the same.
Right-click a ranked folder and choose
**Rank Folders Inside** to see which folders account for space within that
branch. **Top Level** and **Direct Files** keep the selected branch.
Use **Back** to return to a previous branch, or **All Folders** to
return to the whole analysis. The same menu offers
**File Type Breakdown…** or **Extension Breakdown…** to compare its file
types or suffixes using the selected scope. The same menu can
show a checked location in Explorer, open Properties, or copy its path.
Use **Folder Tree** to explore recorded sizes one folder at a time.
It starts in name order for quick paging. Choose a size column or the
Sort menu to order the whole folder by size. From a folder in the Overview
chart, choose **Open Folder in Traverse** to go directly to its checked
location. In Properties, **Open Full Analysis** appears while a scan is
running or there are results to explore.

Scans enumerate metadata. Logical size describes file length. Allocated size
describes recorded filesystem allocation. Hard links, clones, snapshots,
missing fields and incomplete access affect how much storage you might reclaim.
Properties can also report unshared APFS allocation for an eligible file, or
sum it for up to 16 eligible files in the same local folder. The subtotal
excludes blocks shared even between selected files.

Saved analyses survive app launches. Reopening one displays its original scan
date without starting another scan. Refresh can reuse eligible unchanged folder
observations and enumerate changed folders; it writes a new dated result. Lost
event history, changed roots, unavailable access or unsupported scope can require
a full scan. Scan Every Folder explicitly requests complete traversal.

After a comparable refresh or full scan of the same saved folder, **Change
Since Previous Scan** shows the difference in measured file size and file
count. Switch between logical and allocated size when both measurements are
available. Folder changes compare the recorded names, so a rename can appear
as one decrease and one increase. Select a current folder to rank its files,
or expand **Show Changes** on a branch to compare its immediate children.
From a file or folder still in the current catalog, use **Show in Explorer**,
**Properties**, or **Copy Path**.

Forget removes the selected saved analysis, not the files it described. A chart
is an observation, not permission to delete its contents.

## Drives and benchmarks

The Drives window groups topology, volumes, health, benchmarks and analysis.
Selecting a device or refreshing its information does not start a write test.
In Overview, **Partition map** places each verified slice at its reported byte
offset. Select a slice to see its exact byte range and details. Open
**Partition Ranges** to select a slice by name, including slices too small
to click on the map. Gray areas are outside the reported ranges and can
include partition-table metadata.
APFS volumes appear under their shared container in the storage tree.
Select a mounted volume to see filesystem capacity and available space in
Overview or Drive Details. **Open in Traverse** opens that mount in the
active tab of the originating Explorer window. Use Back to return to your
previous location. If macOS reports the volume's used space, Traverse shows
that figure separately from the shared APFS capacity.
In local Preview, choose **Check Space** under **APFS Shared Space** in Drive
Details to see the container’s reported capacity, shared free space and volume
count. The report also shows the selected volume’s usage, quota or reserve
when macOS reports those values.
Expand **Volumes Sharing This Space** to see the reported usage, names and
roles of the volumes in the same container.
For a supported mounted APFS disk image in local Preview, **Rename Volume…**
changes its label while keeping the filesystem and files in place.
Choose **Review Format…** in Overview or Volumes to check the selected storage
before opening Disk Utility. The review shows the current format, device or
volume scope, and any known protection or read-only status. For a device or
container, it lists the child volumes macOS reported and flags gaps in the
storage map. Use **Copy
Identifier** to match it under **View → Show All Devices** in Disk Utility.
When you return to Drives, Traverse refreshes its storage map.

Select a local `.vhdx` file, open **Properties**, and choose **Check Metadata**
to see the virtual disk’s capacity, allocation type, logical and physical
sector sizes, and disk ID. A damaged redundant copy appears as a warning.
An active VHDX log must be handled in a virtual disk tool before checking it.
For an eligible fixed or dynamic VHDX up to 1 GiB with matching redundant
metadata and no parent, choose **Check Guest Layout**. Properties reads the
partition and filesystem headers through the checked block table without
converting or mounting the file.

In a local signed Preview, **File → New → New Disk Image…** creates a new
detached disk image in the current local folder. Use `.img` for a raw image
or `.dmg` for a read-only disk image from 64 to 1,024 MiB. A fixed-format
`.vhd` accepts 64 to 1,023 MiB. Choose a preset or enter a capacity directly.
The ISO 9660 / Joliet layout uses `.iso` and sizes the image from its contents.
Choose an empty GUID map, FAT32 or exFAT with GUID, MBR, or volume only, or
legacy FAT16 with GUID, MBR or volume only. HFS+ and case-sensitive HFSX are
available with GUID, MBR, Apple Partition Map or as a standalone volume.
Choose APFS or case-sensitive APFS for one empty, unencrypted volume in a
raw `.img` or read-only `.dmg`. The **volume only** layouts start at 64 MiB.
The **GUID** layouts start at 66 MiB. Use `.img` when choosing 4 KiB
logical sectors. Traverse checks the completed filesystem and image envelope
before saving the new image. Local Undo removes the image.
**APFS + exFAT (GUID)** creates two separately named volumes in a new
image of at least 130 MiB. Set **APFS size** to split the space yourself, or
leave it empty for a split near the midpoint. The APFS reserve and quota
apply only to the APFS partition. Use a raw `.img` for 512-byte or 4 KiB
logical sectors, or a read-only `.dmg` with 512-byte sectors.
When you choose **Disk Image with Selected Files…**, eligible files go on
exFAT and the APFS volume starts empty.
**APFS + FAT32 (GUID)** creates a separate FAT32 exchange volume instead.
It starts at 130 MiB with 512-byte sectors or 323 MiB with 4 KiB sectors.
Selected files go on FAT32 and the APFS volume starts empty.
**APFS + APFS (GUID)** creates two independent empty APFS containers in
one image. Give each volume a name and set the first volume’s size to choose
the split. The optional reserve and quota apply to the first volume.
Traverse verifies both filesystems before saving the image.
**EFI System + exFAT (GUID)** creates a FAT32 EFI system partition and a
separate exFAT data volume. **exFAT + FAT32 (GUID)** and
**exFAT + FAT32 (MBR)** create two separately named volumes in one image.
Both layouts require at least 128 MiB and align both volume starts to MiB
boundaries. Set **exFAT size** to give that volume a specific capacity, or
leave it empty to split near the midpoint.
The sheet shows both volume capacities after accounting for space reserved
for the partition map. Supported partitioned layouts can also reserve an
unallocated area at the end.
For a raw `.img` with an empty GUID map or a GUID FAT32, exFAT, HFS+, HFSX,
ext4, or APFS volume, choose 512-byte or 4 KiB logical sectors. Standalone FAT32 and
exFAT also offer both sector sizes. A 4 KiB FAT32 volume needs at least 257 MiB,
or 259 MiB for a GUID image that contains it. A populated 4 KiB GUID layout
leaves a whole-MiB-aligned volume that Traverse can edit in a copy. Open the
image with a reader or virtual disk configured for the chosen sector size.

Select up to eight eligible regular files totaling 16 MiB and choose
**File → New → Disk Image with Selected Files…**. The selected layout stores
the copies at the root of the volume, using their data and names. The input
files stay in place. Populated HFS+ and HFSX use ASCII filenames within a
single catalog page. Joliet carries the reviewed Unicode names, while older
ISO 9660 readers show short aliases.

For Linux, choose ext4 as a bare volume or with a GUID or MBR partition
table. Traverse creates a journal-free volume with checksummed metadata.
**Disk Image with Selected Files** adds up to eight regular files at the
volume root with root ownership and owner-only permissions. **Check
Layout** shows the checked ext4 label, UUID and free space.

FAT16 and FAT32 names use up to 11 letters, digits, spaces, hyphens or
underscores and are saved in uppercase. exFAT preserves Unicode in up to
11 UTF-16 units. The image stays detached. **Check Layout** in file
Properties reads the saved partition map and supported boot records directly.
Select a range on the map or use **Inspect Partition** to show its exact byte
offsets and filesystem details. Gray areas can include partition-table metadata.
Expand **Unallocated in GUID usable area** or **Unallocated in primary MBR**
to see the exact offsets. Unallocated space can still contain old data.
For a checked GUID map, it shows the disk and partition GUIDs and any readable
partition names from the map. The partition map can also display checked FAT
volume labels when no partition name is available.
Check Layout reports when it cannot verify the primary or backup GUID copy,
or when their checked records disagree.
In a local signed Preview, select one raw `.img` of up to 1 GiB and choose
**File → Disk Image → Repair → Rebuild GUID Partition Table in New Image…** when one GUID
table checks out and the entire area for its counterpart is empty. The
review shows whether Traverse can recover the primary or backup table.
When both tables agree and exactly one header checksum is invalid, the same
command repairs just that checksum in the new image.
If a raw GUID image was extended with empty space, the command can move its
backup table to the new end after checking both original tables. The
additional space remains unallocated.
An entirely erased protective MBR can also be rebuilt when both GUID
copies match and describe a valid partition layout.
Traverse creates a separate image with the source disk and partition
identifiers. Local Undo removes the new image.
**File → Disk Image → Repair → Rebuild FAT Allocation Table in New Image…** recovers an
entirely zero-filled FAT16 or FAT32 allocation table from its surviving mirror.
The raw image can contain one FAT volume, a GUID map, or primary MBR
partitions. Standalone and GUID FAT32 support 512-byte and 4 KiB logical
sectors. FAT16 and primary MBR require 512-byte sectors.
Traverse checks the surviving cluster links and
preserves the partition layout and all other bytes. The copy stays detached
and can be removed with local Undo.
**File → Disk Image → Repair → Rebuild FAT32 Boot Sector in New Image…** recovers one
zero-filled main or backup FAT32 boot sector in an eligible raw image with
512-byte or 4 KiB logical sectors. The surviving boot sector must agree with the volume layout, both
allocation tables must match, and both FSInfo sectors must be readable.
The action writes a new detached image and changes just the erased sector.
Local Undo removes the new image.
**File → Disk Image → Repair → Rebuild FAT32 Free-Space Information in New Image…**
recalculates the advisory free-cluster count and next free cluster from two
matching allocation tables. It replaces zero-filled FSInfo sectors in a
separate raw image and preserves any intact FSInfo sector,
both partition and boot metadata, and the original file data. Local Undo
removes the new image. Standalone and GUID images support 512-byte and 4 KiB
logical sectors.
**File → Disk Image → Repair → Rebuild exFAT Boot Region in New Image…** recovers one
entirely zero-filled boot region from its checked counterpart in a raw
image. Standalone and GUID exFAT support 512-byte and 4 KiB logical sectors.
Primary MBR partitions require 512-byte sectors. A recovered main region marks the volume
as needing a filesystem check. The original and every byte outside the
repaired region stay intact. Local Undo removes the separate copy.
**File → Disk Image → Format → Rename Volume in New Image…** saves a separate image
with a new filesystem name for an eligible FAT16, FAT32, exFAT, ext4, HFS+,
HFSX, NTFS, or APFS volume.
It accepts checked raw images with an existing filesystem label, including
standalone volumes, GUID partitions, and primary MBR partitions. Standalone
and GUID FAT32 and exFAT volumes also support 4 KiB logical sectors. Checked
fixed VHD files with GUID or primary MBR partitions can be saved as separate
`.vhd` copies with the original footer and identifier. An eligible FAT16,
FAT32, exFAT, NTFS, or APFS volume in a checked fixed VHDX or self-contained uncompressed QCOW2 can
be renamed in a separate raw `.img` copy. The source wrapper stays in place.
The same command renames eligible FAT16, FAT32, exFAT, NTFS, ext4, HFS+, HFSX and APFS
volumes inside a checked, read-only DMG with a 512-byte GUID map, in a separate raw image.
With one eligible APFS container, Traverse checks the original container and the
copy with Apple's read-only APFS checker before publishing.
FAT names use up to 11 supported ASCII characters and are saved in uppercase.
exFAT names use up to 11 UTF-16 code units. ext4 names use up to 16 supported
ASCII characters. The ext4 action checks the clean, journal-free layout
authored by Traverse and updates the label and checksum in every superblock.
GUID ext4 is supported at either logical sector size. HFS+ and HFSX support
31 ASCII letters, digits, spaces, hyphens, or underscores. Traverse checks
its clean, flat catalog in a standalone, GUID, or Apple Partition Map
image and updates the root folder and matching catalog thread together.
**Properties → Check Layout** shows the name and number of files in a
checked HFS catalog. NTFS renaming accepts a standalone raw image or an
eligible GUID or primary MBR data partition in a raw image, fixed VHD,
fixed VHDX, or uncompressed QCOW2. It requires
512-byte sectors, clean NTFS 3.1 metadata and matching primary and mirrored
volume records. It preserves both boot sectors and the partition map. The
new name must fit in the existing label field, up to 32 UTF-16 units.
APFS renaming accepts a checked image with a 64 MiB–1 GiB APFS container,
one unencrypted data volume and no snapshots. The container can be standalone
in a raw image or an eligible partition in a GUID image with 512-byte or
4 KiB sectors. QCOW2 and fixed VHD require 512-byte sectors. A fixed VHD
copy retains its original footer and disk identifier.
Choose the volume when the image has more than one eligible filesystem.
Use up to 64 UTF-8 bytes. The GUID partition name and other partitions stay
as recorded in the original image.
Apple’s filesystem checker verifies both images with read-only access.
Use only one image at a time because they share APFS identifiers.
Local Undo removes the separate copy.
**File → Disk Image → Repair → Rebuild HFS Volume Header in New Image…** can rebuild one
zero-filled primary or alternate HFS+ or HFSX header in a detached image
authored by Traverse. The surviving header, flat catalog, and allocation
bitmap must agree. This works on a standalone volume or a checked GUID or
Apple Partition Map image up to 1 GiB. Only the erased header changes in the
new image. Local Undo removes that copy.
**File → Disk Image → Repair → Rebuild APFS Container Header in New Image…** restores a
zero-filled first block from a checked surviving checkpoint in a detached
APFS data container. It accepts a standalone `.apfs` file, eligible standalone
or GUID `.img` and `.raw` files, or a supported fixed VHDX or self-contained QCOW2 with a
checked GUID partition map. The source and guest are limited to about 1 GiB.
The separate raw image keeps the filesystem identifiers and all guest bytes
outside the recovered header. Use only one image at a time because both carry
the same APFS identifiers. The command checks the descriptor ring, the
selected checkpoint's metadata blocks and the data volume headers. For
containers of at least 64 MiB, Apple’s read-only filesystem checker must
also pass on the new copy before it is saved.
Local Undo removes the separate image.
**File → Disk Image → Resize → Grow Disk Image to New File…** adds unallocated space to a
separate `.img` from a checked raw `.img` or `.raw` of up to 1 GiB. Traverse checks both original GUID tables,
updates the protective MBR and puts the backup table at the larger image's end.
For eligible nonbootable primary MBR data images, the copy keeps the original
MBR sector byte for byte. Existing partitions keep their sizes, contents and
identifiers.
**File → Disk Image → Resize → Shrink Disk Image to New File…** checks the unused space after
the last partition in a checked `.img` or `.raw` and removes a zero-filled
tail in a separate `.img`. A GUID copy
puts its backup table at the new end. A primary MBR copy keeps the same
partition map. Local Undo removes the new image.
Both commands also accept an eligible fixed VHD with a 512-byte GUID or
nonbootable primary MBR data disk.
They save a separate fixed VHD of 64 to 1,023 MiB with a new wrapper identifier.
Its disk and partition identifiers and filesystem data stay the same.
An eligible fixed VHDX or self-contained uncompressed QCOW2 can supply a
checked GUID or nonbootable primary MBR data disk for the same commands.
The separate output is a raw `.img`. Fixed VHDX supports 512-byte and 4 KiB
GUID sectors. Primary MBR and QCOW2 use 512-byte sectors. Shrink checks the
unused guest bytes for old data before writing the smaller image.
Eligible Apple Partition Map images with HFS+ or HFSX and an explicit trailing
free entry also support both commands. A fixed VHD stays VHD. Eligible fixed
VHDX and QCOW2 inputs produce a separate raw copy. The existing volumes stay
the same size and the original image stays in place.
A checksummed read-only DMG with a 512-byte GUID map can also grow or shrink
into a separate raw image. Traverse verifies the whole decoded guest, moves
its backup map, and checks the entire trimmed range for unused, zero-filled
space. It preserves the filesystems and their sizes inside the partitions.
**File → Disk Image → Convert → Convert Disk Image to Raw or VHD…** saves a separate copy
of a checked 512-byte GUID or primary MBR data image. Choose a raw image
to write a fixed VHD, or a fixed VHD to recover its raw disk data. The
partitions and their contents keep the same bytes and positions. Local Undo
removes the new copy.
**File → Disk Image → Convert → Convert VHDX to Raw Image…** saves the disk data from an
eligible local fixed or dynamic `.vhdx` into a separate raw `.img` up to
1 GiB. Traverse checks the block map and fills unallocated blocks with zeros.
The VHDX needs two checked headers and matching region tables, with no
parent image or pending log. Local Undo removes the raw copy.
**File → Disk Image → Convert → Convert Raw Image to Fixed VHDX…** wraps a checked raw
volume or partitioned image in a separate fixed-layout VHDX within 1 GiB.
It carries 512-byte or 4 KiB logical sectors and keeps the guest disk bytes.
Choose a reader that supports the image’s logical sector size. Local Undo
removes the VHDX copy.
**File → Disk Image → Convert → Convert Raw Image or QCOW2…** copies a checked 512-byte-sector
raw image into a separate, self-contained version 3 `.qcow2`, or expands an
eligible uncompressed QCOW2 version 2 or 3 into a raw `.img`. The source and
output each fit within 1 GiB. Unallocated guest space reads as zeros. Undo
removes the new copy.
**File → Disk Image → Convert → Convert Raw Image or Read-Only DMG…** wraps a checked raw
data image in a read-only DMG or saves a separate raw copy of a supported DMG.
Both directions keep the same guest bytes and verify the complete data before
publishing a new file. Raw inputs are 64 to 1,023 MiB in whole MiB sizes.
Uncompressed DMGs use one checksummed block table. Compressed DMGs can use
zlib, bzip2 or LZFSE blocks across one or more checked tables, with a complete
checksummed data fork and up to 1 GiB of guest disk data. This works on
detached image files. Local Undo removes the new copy.
**File → Disk Image → Convert → Change GUID Sector Size in New Image…** switches a checked
raw GUID image between 512-byte and 4 KiB logical sectors. Traverse rewrites
both partition tables in a separate image, preserving disk and partition IDs,
filesystem data, and byte positions. It accepts empty maps and supported
aligned APFS data, HFS+, HFSX, and ext4 partitions. Use a reader configured
for the output sector size. Local Undo removes the copy.
**File → Disk Image → Convert → Convert GUID Image to MBR…** accepts a checked 512-byte-sector
`.img`, `.raw` or fixed `.vhd` with up to four FAT16, FAT32, exFAT, NTFS,
ext4, or eligible non-journaled HFS+ or HFSX data partitions. It preserves
the partition positions and filesystem bytes in a separate `.img` or fixed
`.vhd`. Fixed VHD retains its original footer. NTFS requires agreeing boot
records, checked clean NTFS 3.1 metadata and matching or unset boot offsets.
An eligible fixed VHDX, self-contained uncompressed QCOW2, or checksummed
read-only DMG with 512-byte logical sectors also converts to a separate raw
`.img` with the same guest capacity and filesystem data. The DMG can be
contiguous or use supported compressed blocks.
The copy uses primary MBR records. GUID partition labels and identifiers stay
in the original image.
**File → Disk Image → Convert → Convert Partition Map to GUID…** saves a separate raw `.img` with
a new GUID partition map and new disk and partition IDs. It keeps the positions,
contents, and filesystem identifiers of supported primary FAT16, FAT32, exFAT,
NTFS, ext4, and eligible non-journaled HFS+ or HFSX data partitions.
The source can be a raw `.img` or `.raw`, fixed VHD, fixed VHDX, or
self-contained uncompressed QCOW2 with 512-byte logical sectors.
An eligible primary MBR in a checksummed, read-only DMG can also be converted
to a raw GUID copy. Both contiguous and supported compressed DMGs are accepted.
Traverse requires empty space for the primary GUID table and appends space
for the backup table. These formats can also use one checked extended chain
containing FAT32 or exFAT data volumes. Those volumes keep their positions and
filesystem identifiers. The same command converts an eligible Apple
Partition Map with checked non-journaled HFS+ or HFSX data partitions in
raw images or supported fixed VHD, fixed VHDX and self-contained uncompressed
QCOW2 containers. It keeps each data partition’s name and byte range.
Bootable and hybrid maps are outside this conversion. Local Undo removes
the resulting image.
**File → Disk Image → Convert → Wrap Volume in GUID Image…** puts a checked standalone APFS,
HFS+, HFSX, ext4, FAT16, FAT32, exFAT or NTFS data volume in a new GUID image of up
to 1 GiB. The disk and partition get fresh GUIDs. The volume keeps its file
data and filesystem identifiers. FAT16 requires 512-byte sectors.
FAT32 and exFAT keep their 512-byte or 4 KiB sector size. The copy adjusts their boot
offsets for the new partition and updates both exFAT
boot checksums. NTFS requires a clean 3.1 volume with 512-byte sectors, matching
boot sectors, and an unset disk offset. Traverse keeps that offset unset.
APFS support requires a checked single-store container with ordinary role-free
volumes. Local Undo removes the resulting image.
**File → Disk Image → Partitions → Rename Partition in New Image…** changes one checked GUID
partition label in a separate raw or fixed VHD image. Its filesystem name,
data, position, type and identifiers stay the same. The VHD copy keeps the
original footer. A checked fixed VHDX, eligible QCOW2 or checksummed read-only
DMG can supply data for a separate raw `.img` with the new partition name.
Supported compressed DMGs are decoded as the new image is written. DMG
partition edits require a 512-byte GUID map. The QCOW2 must be self-contained,
uncompressed and use 512-byte sectors. Local Undo removes the resulting image.
The same command can rename an eligible HFS+ or HFSX entry in a checked
Apple Partition Map with 512-byte sectors. The name can use up to 31 printable
ASCII characters. The separate image preserves the filesystem name, all
other map fields, and the partition contents. Fixed VHD retains its footer.
Eligible VHDX and QCOW2 inputs produce a raw copy.
**File → Disk Image → Partitions → Move Partition in New Image…** relocates one eligible FAT16,
FAT32, exFAT, NTFS, APFS, HFS+, HFSX or ext4 data partition in a separate raw or
fixed VHD GUID image. APFS must be an unencrypted data container without
system roles. HFS and ext4 must meet their checked non-journaled conditions.
NTFS requires a checked clean 3.1 volume with 512-byte logical sectors and
matching boot sectors. An existing disk offset is updated in both copies.
Choose a proposed unallocated range. Traverse checks that the entire range is
zero-filled, updates the partition table and any location-dependent boot offsets, and keeps
the partition’s name, identifiers, and file data. The old position is empty
in the new image. The original image stays in place. Undo removes the copy.
A checked fixed VHDX with a 512-byte or 4 KiB GUID map, or a self-contained,
uncompressed 512-byte-sector QCOW2, can supply the original disk data for a
separate raw copy. The same command accepts a checksummed read-only DMG with
a checked 512-byte-sector GUID map, including supported compressed DMGs.
The new image is a raw `.img`.
**File → Disk Image → Partitions → Add Partition in New Image…** creates an empty volume in
unallocated space in a checked raw GUID or 512-byte-sector primary MBR image.
Choose a gap if more than one fits, then its format, capacity, and name.
With 512-byte sectors, both maps support exFAT, FAT16, FAT32, HFS+, HFSX,
and ext4. GUID also supports both APFS case modes. APFS needs an extent
aligned to 4 KiB. For APFS, set an optional reserve and quota in MiB when
adding or formatting a partition in a new image. The values must fit the
selected partition, and a quota must cover the reserve. GUID images with 4 KiB logical
sectors offer FAT32, exFAT, HFS+, HFSX, ext4, and both APFS case modes. For FAT32, the selected
4 KiB range or partition needs at least 257 MiB. MBR requires a primary-only map with
recognized existing volumes. Traverse checks for an unused entry and an
entirely zero-filled range. The original image and existing partition
contents stay in place. Undo removes the new image.
A checksummed read-only DMG with a verified 512-byte-sector GUID map can also
supply the source, including supported compressed images. Traverse checks the
entire guest disk and adds the partition in a separate raw `.img`.
For a checked GUID image with no EFI System Partition, choose **EFI System
Partition** in an eligible gap. It adds a FAT32 volume with an empty `EFI`
directory to a separate image. The volume is 260 MiB on a 512-byte-sector
image and 300 MiB on a raw `.img` or `.raw` with 4 KiB logical sectors. Use
a reader configured for the output sector size. A 512-byte-sector fixed VHD
stays a fixed VHD. A checked 512-byte-sector fixed VHDX or self-contained,
uncompressed QCOW2 produces a raw `.img` copy. The existing GUID identifiers
are preserved. Use one image at a time.
In a plain Apple Partition Map image, choose an entire eligible free entry
for HFS+ or case-sensitive HFSX. Traverse checks the whole entry for old data.
**File → Disk Image → Format → Format Partition in New Image…** makes a separate copy of an
eligible raw GUID or primary MBR image with one selected data partition
replaced by an empty volume. It keeps the selected partition's size and
position, and preserves any GUID partition identity. The source image retains
all its data. This action supports aligned, recognized data partitions of at
least 64 MiB. When an extent ends between whole-MiB boundaries, Traverse
checks its reported capacity and offers formats that fit that exact extent.
Undo removes the new image.
An eligible checksummed read-only DMG with a 512-byte-sector GUID map,
including supported compressed images, can also supply the original for
**Format Partition**, **Remove Partition**, or **Rename Partition**.
Traverse checks the complete source payload and saves the edited layout in
a separate raw image.
The same command can initialize an existing unformatted data partition in a
checked raw, fixed VHD, VHDX, or QCOW2 image with a GUID or primary MBR map.
Traverse checks the entire partition for zero bytes and keeps its size,
location, and any GUID partition identifier.
When the input is VHDX or QCOW2, the edited copy is a raw image. Attach the original
and the edited image separately because the copies share disk and partition
identifiers.
An ordinary single-store APFS data partition without special volume roles or
a volume group can be selected for replacement in the copy. The APFS options
create an empty, unencrypted volume in an eligible, 4 KiB-aligned partition
of a GUID image with 512-byte or 4 KiB logical sectors.
In a plain 512-byte-sector Apple Partition Map image, the same action replaces
a checked HFS volume with HFS+ or case-sensitive HFSX. The partition keeps its
position and size. Traverse keeps the map entries around it and refuses a
selected partition with boot information.
**File → Disk Image → Format → Format Volume in New Image…** uses the capacity
of a checked standalone volume to create a separate empty `.img`. Choose a
supported format and volume name. A completely zero-filled guest in a raw
image or a supported VHD, VHDX, or QCOW2 can supply the capacity too. A checked
read-only DMG with one standalone volume and a matching data checksum can
supply the capacity for a new raw `.img`. Supported compressed DMGs are
verified against their entire decoded contents. A clean standalone
NTFS 3.1 image needs 512-byte sectors, a zero boot offset, and matching boot
records. APFS also accepts an optional space reserve and quota within the new
volume’s capacity. Traverse checks the new filesystem before publishing it.
Use **Save as a Fixed VHD**, **Save as a Fixed VHDX**, or **Save as QCOW2** when
the source is eligible and you want a new file in the same container. The fixed
formats receive a new disk identifier. Local Undo removes the new file.
**File → Disk Image → Partitions → Remove Partition in New Image…** makes a separate image with
one eligible data partition replaced by zero-filled, unallocated space. The
original keeps the partition and its files. A primary MBR image must have at
least one other partition. The new image can be undone through local history.
An unformatted GUID or primary MBR data partition can also be removed after
Traverse checks the full extent for zero bytes.
In a plain Apple Partition Map image, removing an eligible HFS partition
marks that same entry as free. You can reuse it with **Add Partition in New
Image…**.
An eligible fixed `.vhd` with a 512-byte Apple Partition Map also supports
adding, formatting, moving, and removing a checked HFS partition or free entry.
Traverse keeps the fixed VHD footer and disk identifier in the separate copy.
The Add, Format, and Remove commands also work on eligible fixed `.vhd`
files with standard 512-byte-sector GUID or primary MBR tables. They make a separate
`.vhd` at the same capacity and keep the original disk identifier and exact
footer. The original file stays in place.
The same three commands also accept an eligible fixed VHDX with a verified
512-byte- or 4 KiB-sector GUID table, or a checked self-contained,
uncompressed QCOW2 with a 512-byte-sector GUID table. Both also accept checked
512-byte-sector primary MBR tables. They save a raw image
with the same capacity and all other partitions preserved. The original
container stays in place.
A checked 512-byte Apple Partition Map in either container also supports Add,
Format, Move, and Remove for eligible HFS+ or HFSX partitions and free entries.
These edits produce a separate raw `.img` and keep the selected container.
**File → Disk Image → Partitions → Copy Partition to New Image…** saves a checked
partition from a raw or fixed VHD image as a separate `.img` in the
same folder. It also accepts eligible GUID or 512-byte primary MBR
partitions in a checked fixed VHDX or self-contained uncompressed QCOW2.
A checksummed read-only DMG can supply a partition from its checked
512-byte GUID map, including from a supported compressed block table.
The review offers eligible
single-store APFS, journal-free
HFS+/HFSX and journal-free ext4 partitions. Checked FAT16, FAT32 and exFAT
partitions copy into a standalone image with adjusted boot offsets and, for
exFAT, matching boot checksums. The copied FAT32 or exFAT volume keeps its
512-byte or 4 KiB sector size. Eligible clean NTFS 3.1 partitions with 512-byte
sectors also copy into a standalone image. Traverse checks both NTFS boot
records and sets their recorded partition offsets to zero. Use **Check
Layout** to inspect the result.
**Grow FAT Volume to New Image…** gives a checked standalone FAT16 or
FAT32 volume more free space in a separate image. It keeps the existing
cluster numbers, contents and sector size. FAT16 uses spare entries in its
two existing allocation tables. FAT32 can expand its tables. The size
range depends on the checked FAT geometry.
**Shrink FAT Volume to New Image…** saves a smaller copy of a checked
standalone FAT16 or FAT32 volume. The FAT16 path uses 512-byte sectors and
keeps both FATs, the root directory and allocated data in place. Both paths
check that the removed tail is unused and zero. The original image remains
available and the copy can be removed through local Undo.
**Grow FAT Partition in New Image…** and **Shrink FAT Partition in New
Image…** resize a checked FAT16 or FAT32 data partition in a separate image.
Supported layouts include GUID or nonbootable primary MBR with 512-byte
sectors. GUID FAT32 also supports 4 KiB sectors. Growth needs an adjacent
zero-filled gap. FAT16 growth additionally needs unused space in both
existing allocation tables, so a previously reduced FAT16 partition can
often grow back as far as its original size. Shrink frees a checked
zero-filled tail. Traverse preserves the existing cluster numbers, other
partitions, and overall image size.
**Grow exFAT Volume in New Image…** adds free space to a checked standalone
exFAT `.img` or `.raw` volume. Traverse expands the allocation table and
bitmap, keeps the files at their existing cluster numbers, and verifies the
larger copy before publication. The current size limit for the new image is
1 GiB. Local Undo removes the copy.
**Grow exFAT Partition in New Image…** expands an eligible partition
into adjacent empty space in a separate `.img` or `.raw` copy of up to
1 GiB. The partition and its allocation grow together. The image keeps
its overall size, disk and partition identifiers and other partitions.
The same GUID and primary MBR layouts are supported as for FAT32.
**Shrink exFAT Partition in New Image…** frees an unused, zero-filled tail
as unallocated space in a separate image copy. The existing files, allocation
bitmap chain, partition identifiers and overall image size are preserved.
**Shrink exFAT Volume to New Image…** removes a zero-filled tail from a
separate copy of an eligible standalone exFAT `.img` or `.raw` volume. The
volume must be clean, with one allocation table and only regular files at its
root. Traverse checks every allocated cluster and keeps the existing file
positions, volume name, serial and sector size. The allocation bitmap must fit
its current cluster chain at the new size. Local Undo removes the new copy.
**Resize ext4 Volume in New Image…** saves a larger or smaller copy of an
eligible standalone ext4 `.img` or `.raw` volume with one block group. It
checks the file directory, inode table, checksums and allocation, and keeps the
files at their existing block addresses. Choose a size from 16 to 128 MiB.
Shrinking requires an unused, zero-filled tail. Local Undo removes the new copy.
**Grow ext4 Partition in New Image…** and **Shrink ext4 Partition in New
Image…** use the same checked allocation in a separate GUID or nonbootable
primary MBR image. Growth needs an adjacent zero-filled gap. Shrink releases
an unused zero-filled tail to the partition map. The disk capacity and other
partitions remain intact.
The ext4, FAT32 and exFAT partition growth and shrink commands also accept
eligible partitions inside checked fixed VHD, fixed VHDX and self-contained
uncompressed QCOW2 images. A fixed VHD copy keeps its exact footer and disk
identifier as `.vhd`. VHDX and QCOW2 sources produce a raw `.img` with the
same virtual disk capacity.
Checked contiguous and supported compressed read-only DMGs with a 512-byte
GUID map also support shrinking eligible FAT16, FAT32, exFAT and ext4
partitions and growing eligible FAT16 and ext4 partitions. Traverse verifies
the entire original guest and writes a separate raw image.
For a standard MBR extended chain, it can show up to 16 logical partitions
when it can check the partition ranges and a supported filesystem header.
It can also inspect an Apple Partition Map or a FAT16, FAT32, or exFAT image that
contains a single volume without a partition table. Supported single-segment
`.dmg` images can be inspected in place, including layouts inside zlib, bzip2,
and LZFSE blocks. Where HFS+ or HFSX headers agree on the geometry, Properties
also displays allocation-block size, reported free space, and journal status.
This also works for standalone `.hfs` and `.hfsx` volumes whose matching
headers describe the complete image.
For a fixed-format `.vhd`, Check Layout verifies the footer and displays the
virtual disk identifier, capacity, and any supported layout inside it.
For eligible `.qcow2` files, Check Layout verifies the allocation and shows
the virtual capacity and supported guest partition and filesystem headers.
It reads self-contained version 2 or 3 images with standard uncompressed
clusters. External backing files, snapshots, encryption, and compressed
clusters are outside this check.
For a supported ext4 partition or standalone image, it checks the superblock
checksum and shows the declared size, block size, reported free space, volume
label and UUID when present, and filesystem state including the read-only flag.
For NTFS, agreeing primary and backup boot records show declared capacity and
cluster size. When the mapped and mirrored volume records also agree, Check
Layout shows the NTFS version and volume label when present, with a warning
when the volume is marked dirty. For supported APFS containers, Check Layout
shows the container identity when available. A checked object map can also show volume identities,
reported roles and group identities, case behavior, recognized encryption
flags, and the allocation, reserve, quota, file and snapshot figures recorded
in their headers.
After checking the layout of an eligible standalone unencrypted APFS data
image from 64 MiB through 1 GiB, choose **Verify APFS**. In an eligible GUID
image, select an APFS data partition and use the same action. A checked
fixed VHD, fixed VHDX, self-contained uncompressed QCOW2 or checksummed
read-only DMG can also supply the guest data. For a partition or wrapped
image, Traverse stages only the chosen extent in private temporary storage.
The macOS checker receives a read-only descriptor and reports whether the
check finished without warnings. The image stays detached and unchanged.
For `.iso` and `.cdr` files with a checked ISO 9660 descriptor set, Check
Layout shows the volume label, capacity and block size. A hybrid image can
also show its independently checked partition map.
For an eligible clean exFAT volume, Check Layout reads the label and reports
free space after checking the allocation bitmap and case table.
For an eligible FAT16 or FAT32 volume, it counts free entries in the active
allocation table and compares enabled mirrors. When it can read the boot
geometry but cannot establish free space, it explains whether the copies
disagree, the entries could not be verified, or the check reached its limit.
Check Layout verifies the structures it reads and leaves the image detached.
Use **Copy Layout** on a checked result to copy the scheme, capacity, sector
size, partition bounds and any checked unallocated ranges as plain text.

SMART readings require supported hardware and the admitted reader. Live monitoring
is opt-in and internal-only; readings retain their dates and unavailable values.
USB enclosures and other devices vary, so an unsupported result is not a healthy
reading.

In the temperature chart, point at a reading to inspect its time, temperature,
spare capacity and endurance used. Click to keep that reading selected while
live values advance. Use the arrow buttons to browse samples with the keyboard,
or **Latest** to resume following the newest one. Benchmarks use the same chart
for the samples captured during the selected run.

Use **Copy SMART Reading** to copy the timestamp, warnings and reported
measurements from the displayed reading. If the screen still shows an earlier
reading, the copied text says so. It leaves out drive names, paths and hardware
identifiers.

To benchmark, choose a writable folder and start a sequential, random 4 KiB
or random 16 KiB workload. Traverse writes and verifies its own scratch file,
reports cache and flush settings, then cleans up. Choose Compact, Quick,
Standard or Extended to set the workload size. Compare completed runs with
matching settings to see how the same file workload performed.
The benchmark shows the free space the run needs and how much was available
when you chose the test folder. Traverse checks space again at the start.

Use **Repeat Benchmark** to run a completed result’s settings again in the
same selected folder. Traverse shows the earlier result beside the new one
when their measured conditions match. A protected drive or a new folder
selection requires a fresh run.

The comparison picker also lists matching completed runs from other volumes
in this session. Both volume names and times appear above the measurements.
Complete suites appear when all stages match their settings. Select a stage to
inspect its measurements. Recent benchmarks keep the suite together and retain
the baseline when you repeat it. Each comparison shows the selected and
reference rates and P95 latency for the write and read phases.

Choose **Quick Mix** for a 64 MiB sequential pass followed by a 16 MiB random
4 KiB pass. **All Workloads** follows those with a 16 MiB random 16 KiB pass.
Traverse finishes and cleans up each stage before starting the next. If you
stop, completed stages remain available and later stages show as not started.
Cards, charts and comparisons show sequential rates
in MB/s and random rates in operations per second (IOPS). Measurement
Details provides both rates and shows where completed block calls
land in the latency distribution, with P50/P95/P99 labels on the containing
ranges. Copy Results includes those range labels in text and the original
distribution in JSON. **Copy Results** offers a tab-separated metrics table
for the selected run or the whole suite. Partial or failed
runs keep their progress facts, with unfinished speed and latency measurements
left blank. Shared reports leave out drive names and private recovery paths.
When a matched run or suite is open, **Copy Results → Comparison
table** copies the displayed phases and P95 latency as tab-separated text
for a spreadsheet or report.

In **Drives → Devices**, **Review Format…** shows the selected storage's device
identifier, current filesystem, partition map, protection and reported child
volumes. Copy
the identifier to locate the same storage in Disk Utility. **Open Disk Utility…**
checks the selection against a fresh storage map before opening the utility.
Use Disk Utility for destructive formatting and partitioning.

For a local raw `.dmg`, `.img` or `.raw` file, **Properties → Check Layout**
reads the GUID partition map and shows the reported partition sizes and APFS
container header details it can verify from the image file.

## Feedback and crash reports

Use **Help → Diagnostic Details…** to review and copy the app version,
interface settings, and the last completed folder-access check. The report
stays on your Mac until you share it.
Open **Help → About Traverse → Third-Party Licenses…** for the bundled
license texts. About also links to several of the open-source projects
Traverse uses.

After an update, the notice offers **What’s New…** and a checkbox for future
notices. Change that choice later under **Settings → General → Show What’s
New after updates**. You can open What’s New from Help at any time.

Help → Crash Reports & Feedback keeps the report editable. Add what happened,
steps to reproduce it and any context that helps. Device information is included
by default: available capture-time model/core facts and a separately labelled
current CPU/RAM snapshot. You can edit the report before sharing. The privacy
helper hides common private details; review the text yourself too.

Open GitHub Draft prefills the reviewed report when it fits the browser URL
limit. Longer reports produce a clearly abbreviated draft; Copy Report and
Save Report keep the full text. Opening a draft sends its contents to GitHub and
browser history, but you still choose whether to publish the issue. Native
captures stay local and are never uploaded automatically. See [Privacy](../../PRIVACY.md).
