<p align="center">
  <img src="docs/media/branding/traverse-icon.png" width="128" height="128" alt="Traverse app icon: a blue folder and compass">
</p>

<h1 align="center">Traverse</h1>

<p align="center">
  <a href="https://github.com/Respawn-Studios/Traverse/releases/latest"><img src="https://img.shields.io/github/v/release/Respawn-Studios/Traverse?color=007AFF" alt="Latest Traverse release"></a>
  <a href="docs/engineering/DEVELOPMENT_SETUP.md"><img src="https://img.shields.io/badge/macOS-15%2B-007AFF?logo=apple&amp;logoColor=white" alt="macOS 15 or later"></a>
  <a href="docs/engineering/DEVELOPMENT_SETUP.md"><img src="https://img.shields.io/badge/architecture-Apple%20Silicon%20%2B%20Intel-555555" alt="Apple Silicon and Intel"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPLv3-2EA043" alt="GPLv3 license"></a>
  <a href="https://discord.gg/UdKp2uQBQy"><img src="https://img.shields.io/badge/Discord-join_us-5865F2?logo=discord&amp;logoColor=white" alt="Join the community on Discord"></a>
  <a href="https://buymeacoffee.com/respawnstudios"><img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support_the_studio-FFDD00?logo=buymeacoffee&amp;logoColor=black" alt="Support Respawn Studios on Buy Me a Coffee"></a>
</p>

<p align="center">
  <img src="docs/media/branding/traverse-banner.png" alt="Traverse, a native macOS file explorer">
</p>

<p align="center">
  A native Mac file explorer by <strong>Respawn Studios</strong>. Keep folders side by side,<br>
  move between local files and servers, work inside archives, and edit text<br>
  without leaving your workspace.
</p>

<p align="center">
  Traverse is <strong>free and open source under <a href="LICENSE">GPLv3</a></strong> for<br>
  <strong>Apple Silicon and Intel Macs running macOS 15 or later</strong>.<br>
  This is an early release, and we'd love your feedback. Check the release notes<br>
  for what's included in your download, especially an older beta.
</p>

<p align="center">
  <a href="https://github.com/Respawn-Studios/Traverse/releases">Releases</a> ·
  <a href="docs/guides/features.md">Feature guide</a> ·
  <a href="https://github.com/Respawn-Studios/Traverse/wiki">Wiki</a> ·
  <a href="CHANGELOG.md">Changelog</a> ·
  <a href="PRIVACY.md">Privacy</a> ·
  <a href="CONTRIBUTING.md">Contributing</a> ·
  <a href="https://discord.gg/UdKp2uQBQy">Discord</a>
</p>

<table align="center">
  <thead>
    <tr><th align="center">Take a look</th><th align="center">Get involved</th></tr>
  </thead>
  <tbody>
    <tr><td align="center"><a href="docs/guides/features.md">What's in Traverse</a></td><td align="center"><a href="https://github.com/Respawn-Studios/Traverse/discussions">Suggest an idea</a></td></tr>
    <tr><td align="center"><a href="docs/ROADMAP.md">Where we're heading</a></td><td align="center"><a href="https://github.com/Respawn-Studios/Traverse/issues">Report a bug</a></td></tr>
    <tr><td align="center"><a href="https://github.com/Respawn-Studios/Traverse/releases">Downloads and release notes</a></td><td align="center"><a href="CONTRIBUTING.md">Build it yourself</a></td></tr>
  </tbody>
</table>

<p align="center">
  <a href="docs/media/screenshots/dual-pane-dark.png"><img src="docs/media/screenshots/dual-pane-dark.png" width="760" alt="Traverse 0.6.0 dual-pane workspace in Dark Mode with Git status footer and sidebar tags"></a>
</p>

## Make room for your files

- **Tabs, up to four panes, and Miller Columns.** Keep a source folder beside
  its destination, open several locations in each pane, switch between Details,
  List, Icons, and native AppKit Miller Columns (`Columns` view), and move tabs
  between panes.
- **Finder or Explorer starting point.** Pick a Finder or Explorer experience
  preset in Guided Setup or Settings, then customize any individual shortcut,
  tag, or chrome option freely.
- **Direct handoffs across local, cloud, and servers.** Drag and drop smoothly
  between local folders, 9 cloud storage providers, SFTP, SMB, and archives
  with zero-prompt transfers and live status-bar progress.
- **A customizable sidebar with Finder Color Tags.** Pin folders, attach standard
  or custom Finder Color Tags, search tagged files globally across your Mac
  (including hidden folders when Show Hidden Files is enabled), tint tagged
  folder icons automatically, unify SMB/SFTP/Cloud under **Network**, or open
  **Customize Sidebar…** for custom SF Symbols, custom image icons, colors, and
  category ordering.
- **Full Theme Engine and Live Theme Studio.** Customize Liquid Glass
  transparency and Solid color tones globally or per section (Title and Tabs,
  Navigation Bar, Sidebar, File Canvas, Status Bar, Editor Chrome, and Cards)
  with an automatic WCAG AA readability guard and live dynamic previews in
  Onboarding and Settings.
- **Default Folder App and Desktop double-click integration.** Set Traverse as
  your macOS default folder app (`NSFileViewer`) to route Show in Finder actions
  and optionally open Desktop folders, mounted drives, and aliases on
  double-click, with one-click Restore Previous and Restore Finder options.

<p align="center">
  <a href="docs/media/tutorials/tabs-and-panes.gif"><img src="docs/media/tutorials/tabs-and-panes.gif" width="600" alt="Arrange tabs and folder panes in Traverse 0.2.0"></a>
</p>

## Get everyday file work done

- **Cut, Copy and Paste in plain sight.** Use the toolbar, menus, context actions
  or keyboard. Create folders and text files, duplicate items, or put a selection
  into a new folder.
- **Rename with a preview.** Add text, replace text or number a batch of names.
  Review the Before/After list before applying the change.
- **Choose what happens at a collision.** Skip or Keep Both, with explicit Replace
  and folder Merge choices where supported. Inspect queued work, pause waiting
  jobs, stop an active operation and review its result.
- **Undo and native Trash.** Review recorded operations and restore eligible
  changes. Items moved to macOS Trash by Traverse stay together in its recorded
  Trash groups, with a dedicated Restore view.

<p align="center">
  <a href="docs/media/tutorials/folders-and-drag-drop.gif"><img src="docs/media/tutorials/folders-and-drag-drop.gif" width="600" alt="Create and rename a folder, then drag a file into another pane"></a>
</p>

[File operations, conflicts and recovery](docs/guides/features.md#file-operations-and-recovery)

## Work inside archives

- **Browse archives like folders.** Open ZIP, TAR, TAR.gz and TAR.bz2 tabs,
  navigate their folders, and preview supported text, hex and images.
- **Make changes inside.** Rename, add, remove, duplicate or move supported
  members, create files and folders, and edit text. Update the original or save
  a separate copy, with guarded Undo for eligible changes.
- **Compress and extract with fewer steps.** Choose a Quick Compress format in
  Operations settings, then compress in one click. Compress… and Extract… keep
  the full controls available, including supported compression settings.
- **Drag straight into Finder.** Deliver a supported file or folder from ZIP or
  TAR, including gzip and bzip2 variants. Completed exports support Undo after
  reopening Traverse. Archive selections can also copy into another local pane.

[Archive formats and limits](docs/guides/features.md#archives)

## Edit the file you are working on

- **One native editor for local and supported remote text.** Open documents in
  tabs or separate windows, save changes, and keep saved versions for review.
- **Find and change text.** Use Find/Replace, search across open editors, jump to
  lines and compare the current buffer with its last loaded or saved text.
- **Useful editing tools.** Syntax highlighting, indentation, JSON/JSONC
  formatting, line comments, line sorting and surrounding pairs share native
  text selection and Undo. JSON bracket completion and indentation have their
  own preferences.
- **Text inside archives too.** Edit an eligible ZIP or TAR member in the same
  editor, save it through the archive review, or save a text copy elsewhere.

[Editor behavior and saved versions](docs/guides/features.md#text-editor)

## Bring your cloud drives and servers into the workspace

- **9 direct cloud providers alongside SFTP and SMB.** Connect Google Drive,
  Microsoft OneDrive, Dropbox, pCloud, kDrive, Koofr, WebDAV/Nextcloud,
  Seafile, and S3-compatible object storage right next to SFTP/SMB servers and
  local drives.
- **Zero-prompt cross-pane transfers and live cloud editing.** Drag files
  between any two panes (local, cloud, or server), preview with Quick Look,
  rename inline, and edit cloud text files directly in Traverse Editor.
- **Open a saved connection with one click.** Use This Mac or the unified
  **Network** sidebar section to reconnect with isolated Keychain credentials.

<p align="center">
  <a href="docs/media/screenshots/this-mac-dark.png"><img src="docs/media/screenshots/this-mac-dark.png" width="760" alt="Traverse 0.6.0 This Mac overview showing mounted drives, Network Storage, and Finder Color Tags"></a>
</p>

[Connections, cloud drives and transfer scope](docs/guides/features.md#sftp-and-smb)

## See where your storage goes

- **Understand folder usage.** View charts, largest files and type/purpose
  breakdowns from filesystem metadata. Compare logical and allocated size.
- **Keep analyses across launches.** Reopen dated results without another scan,
  refresh eligible changed folders, or request a full scan when you want one.
- **Inspect drives.** View device and volume information, read SMART data on
  supported hardware, or run an explicit verified file benchmark in a folder
  you choose. Supported internal health monitoring is opt-in.

<p align="center">
  <a href="docs/media/tutorials/storage-analysis.gif"><img src="docs/media/tutorials/storage-analysis.gif" width="600" alt="Explore storage usage and change chart breakdowns in Properties"></a>
</p>

[Analysis and drive tools](docs/guides/features.md#storage-analysis)

## Settle into your own Mac workflow

- **Mac, Explorer or Custom keys.** Choose familiar behavior, configure actions
  and enable Control aliases for tabs, navigation and file commands. Text fields
  and editors keep their native editing shortcuts.
- **Find without opening everything.** Filter loaded items as you type, search
  filenames or indexed metadata, and use current-folder Find on servers.
  Quick Look and Properties remain close to the selection.
- **Choose how it looks and moves.** Use the Live Theme Studio with independent
  Liquid Glass transparency or Solid tones, appearance choices, an enlarged
  interface, and Full, Reduced, or Off motion. System Reduce Motion and Reduce
  Transparency take priority.
- **Editable Properties (`⌘I`).** Identify files and folders at a glance with a
  prominent icon and name header, edit Finder tags and comments, adjust POSIX
  permissions and locks, and pick either a per-file or global Open With app.
- **Privacy-first App Logs and automatic storage hygiene.** Rolling local
  operational logs expire automatically (1, 3, or 7 days within a 16 MiB cap),
  redact usernames and personal paths by default, and optionally attach redacted
  pre-crash breadcrumbs to Crash Reports. Automatic background maintenance cleans
  up finished Sparkle update archives, cloud preview caches, and stale temp files.

<p align="center">
  <a href="docs/media/tutorials/address-bar-suggestions.gif"><img src="docs/media/tutorials/address-bar-suggestions.gif" width="480" alt="Type a folder address, choose a dropdown suggestion and navigate with breadcrumbs"></a>
</p>

[Workspace and keyboard details](docs/guides/features.md#workspace-and-navigation)

These recordings were supplied by the project maintainer. Click a demo to open
it at its original size. [Recording details and text alternatives](docs/media/tutorials/README.md).

## Get Traverse

Find downloads and release notes on
[GitHub Releases](https://github.com/Respawn-Studios/Traverse/releases).
The signed, notarized direct edition is available outside the Mac App Store.
You can also install it from our
[official Homebrew tap](https://github.com/Respawn-Studios/homebrew-tap):

```sh
brew install --cask respawn-studios/tap/traverse
```

If Homebrew asks for permission to load the cask, run
`brew tap respawn-studios/tap` and `brew trust --cask respawn-studios/tap/traverse`,
then run the install command again.

Requires macOS 15 or later. Choose the Apple Silicon or Intel download, or let
Homebrew pick for you. Both signed, notarized Apple Silicon (`arm64`) and Intel
(`x86_64`) direct installers are built and verified for macOS 15 or later.

Coming from a private beta? Finish pending operations there and quit it before
installing. The direct edition keeps its settings and recovery records in a
separate profile.

## Privacy

Browsing and analysis use metadata; opening, editing, copying and archiving read
file contents for the action you request. Traverse has no usage analytics or
automatic crash-report upload. Optional local crash reports can be reviewed
before you choose to share them. Server connections and update checks have their
own network behavior, explained in [Privacy](PRIVACY.md).

## Build and contribute

Use Xcode with Swift 6, Python 3 and the documented pinned Rust toolchain.
Release-signing credentials are not needed for local development. Follow the
[setup guide](docs/engineering/DEVELOPMENT_SETUP.md), then run from the repo root:

```sh
python3 -B tools/dev.py build
python3 -B tools/dev.py run --skip-build
```

[Contributing](CONTRIBUTING.md) covers source layout and relevant checks.
[Documentation](docs/README.md) covers the browser, file operations and architecture.
Bug fixes, clearer documentation and feature ideas are welcome.

You keep your copyright. Contributions use GPLv3; no CLA is required.

## AI-assisted development

Traverse is built with assistance from AI tools for coding, debugging, and
testing, while product direction, architectural decisions, final review, and
responsibility for every shipped release remain human-led.

Contributors are welcome to use AI tools when working on Traverse as well. We
simply ask that you review, test, and stand behind the quality, clarity, and
reliability of any code or documentation you submit.

## License and community

GPLv3 permits personal, internal company and commercial use under its terms.
[Optional commercial permissions](COMMERCIAL-LICENSING.md) are available for uses
that need additional rights. They do not remove the GPL option. See
[Licensing](LICENSING.md) for dependency terms and [Trademarks](TRADEMARKS.md) for
names, icons and public forks.

Ask questions in [Discussions](https://github.com/Respawn-Studios/Traverse/discussions)
or [Discord](https://discord.gg/UdKp2uQBQy), report bugs in
[Issues](https://github.com/Respawn-Studios/Traverse/issues), and explore the
[roadmap](docs/ROADMAP.md). Follow [Security](SECURITY.md) for private vulnerability
reports. For business enquiries, email [hello@respawn-studios.com](mailto:hello@respawn-studios.com).

You can [support Respawn Studios on Buy Me a Coffee](https://buymeacoffee.com/respawnstudios).
Support is voluntary, helps the studio's projects and unlocks no application features.
