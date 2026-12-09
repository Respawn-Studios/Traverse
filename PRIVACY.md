# Privacy in Traverse

This describes Traverse's direct release and current source. Older
beta builds retain their own published release notes and feature limits.

Traverse processes your file work on your Mac. The app has no advertising SDK,
usage analytics, tracking identifier or automatic crash-report submission.
Optional development support does not track whether you donated or unlock
features. This describes Traverse's own behavior; macOS and services you choose
to use have their own settings and policies.

## Files, search and connections

Browsing and storage analysis are metadata-first. Opening, editing, previewing,
hashing, copying or archiving a file reads its contents as required. With **Show
thumbnails in Icons view** enabled, Traverse reads supported visible local
images, PDFs and embedded Office thumbnails. It renders them in memory and
skips online-only files. Local
preferences, remembered locations, analyses and recovery data stay in the
selected app data location. Traverse has no background file-content index or
cloud inference.

Cloud availability comes from macOS. **Download from iCloud** and **Get Latest
Version** ask macOS to fetch the files you select through your configured iCloud
account. **Reveal in Finder** hands off the selected locations to Finder.
Development builds can also create or copy items into a chosen iCloud folder
and rename or move eligible items there. Traverse can stage new file data and
keep a private local record to check an interrupted operation. macOS handles
iCloud sync and supplies the status Traverse displays.

Development builds with Google Drive let you sign in through Google's browser
flow. You can share specific files or folders, or open My Drive when the build
has that connection configured and you grant access. The My Drive connection
checks Google's account identifier and shows its display name and reported
storage when Google supplies those fields. These details stay in memory.
Traverse uses names, identifiers, folder locations, permissions, versions, sizes
and available checksums to list Drive items and check the actions you choose.
It reads file contents for explicit snapshots, previews, comparisons, downloads
and editable local copies. Create, copy, upload, rename, move, Trash and Restore
requests go directly from your Mac to Google. A local file upload also sends
the selected bytes. Google applies the destination folder's sharing rules when
items are created, copied or moved there. In Development builds with Google Docs
editing enabled, a reviewed edit sends the changed text and document revision
directly to Google.

Traverse holds the access token in memory for the session. If you choose
**Keep me signed in**, Traverse stores the My Drive refresh credential in
your macOS login Keychain and uses it for that exact app client and account.
**Sign Out on This Mac** clears that saved sign-in. Private activity records can
retain an account binding, item and folder identifiers, names, versions and
checksums to check an uncertain action. Use **Review** to verify or forget a
record, and **Disconnect** to end the live session. Local copies you
save stay in the location you choose. You can revoke Traverse's access in your
[Google Account connections](https://myaccount.google.com/connections).
Traverse handles information from Google Workspace under the
[Google Workspace User Data and Developer Policy](https://developers.google.com/workspace/workspace-api-user-data-developer-policy),
including its Limited Use requirements.

Open With and Compare Files hand the selected paths to another local app.
Open Terminal Here hands off the current folder. Those apps use their own
settings, permissions and privacy policies.

SFTP and SMB communicate with the server you select. Those connections are not
local-only operations. Saved sign-in information uses the macOS Keychain only
when the relevant Remember option is chosen; connection profiles and refreshed
certificate access keep their own consent and verification rules. An account
with an administrative role does not grant the app permission to bypass a
server's filesystem permissions.

## App logs and crash reports

App Logs contain bounded technical events, operational breadcrumbs, versions,
timings and failure codes. Operational activity logging is enabled by default
with an opt-out toggle in Settings, expires automatically after 3 days by
default (configurable to 1, 3 or 7 days), and stays within a 16 MiB rolling
cap on this Mac. File contents, credentials and tokens are never logged. By
default, Strict privacy redaction masks your macOS username, home path, remote
hosts, emails, IP addresses and personal item names before copying logs or
optionally attaching recent pre-crash breadcrumbs to a Crash Report. Export is
always an explicit action; review the text before sending it anywhere.

Local crash capture is separately controllable in Settings. A native capture can
contain process paths, loaded-image information, exception text and register
values. It stays in a private app-owned location, subject to both a five-report
count and a 4 MiB storage limit for the encoded catalog and any pending capture.
Traverse reserves a slot and up to 1 MiB for the next native capture before
enabling it. If storage cannot be confirmed or is full, Traverse keeps existing
data and pauses new capture. Capture cannot cover every termination, power loss,
hang or worker failure. It does not replace macOS's own crash reporting.

Help → Crash Reports & Feedback creates an editable sharing projection. It omits
native paths, registers, memory contents and free-form exception messages.
Binary UUIDs, code addresses and system/app versions remain useful for debugging
and can identify software versions. Add comments only if you intend to share
them. Hide Private Details is a convenience for common paths, URLs and contact
information, not a guarantee of anonymity. Inspect the final text yourself.

Reports include device details by default. Where the native capture provides
them, the hardware model and physical/logical core counts describe the Mac at
capture. A separate editable snapshot adds the current CPU family, logical
processor count, installed RAM and Traverse's resident memory when you prepare
the report. Current measurements are clearly labelled and do not describe the
moment of a past crash. Traverse does not collect serial numbers, device
identifiers, hostnames, memory contents or a background performance history.

Open GitHub Draft puts the reviewed text in a browser URL. Opening it sends that
text to GitHub and browser history before you submit the issue. Reports that
exceed Traverse's URL limit become explicitly abbreviated drafts; Copy Report
and Save Report keep the full reviewed text. Traverse never submits the issue.
You choose whether to attach material and publish it. GitHub issues may be public;
attachments upload as soon as they are attached, before an issue is submitted.
Never attach keys, tokens, private files or an unreviewed native capture.

Remove Local Copy removes Traverse's retained copy, not an OS report, a browser
copy, a backup or a GitHub issue. Ordinary deletion does not promise secure
erasure from SSDs or snapshots. Crash-capture preference changes apply on the
next launch.

## Updates and external links

Update checks contact the selected Respawn Studios feed when requested or when
you enable automatic checking. The direct edition uses a separate feed from the
older scoped edition. System profiling and automatic crash upload are disabled.
Normal network infrastructure can still observe a request's IP address and
technical HTTP data; this is not a claim that contacting a server is anonymous.

Source, community, documentation and voluntary-support links open the chosen
site in your browser. GitHub, Discord and Buy Me a Coffee have their own privacy
policies. Traverse does not load those pages or payment forms in the background.

For a vulnerability, do not post private evidence in a public issue. Use the
repository's private vulnerability-reporting channel when it is enabled. General
questions belong in the [community](https://discord.gg/UdKp2uQBQy) or
[project repository](https://github.com/Respawn-Studios/Traverse).
