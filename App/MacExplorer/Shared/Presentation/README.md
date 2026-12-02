# Shared presentation

ToolWindowPresentation.swift owns window allocation, chrome, placement and tool
motion. Appearance.swift supplies semantic materials and the same appearance
choice to AppKit windows and SwiftUI. InterfaceSizing.swift owns the app-wide
sizing and settings binding. BrowserMotionPreferences.swift owns motion
policy. Reuse these from feature controllers; no file-operation authority belongs
here.

`InterfaceAccent` supplies the app accent to AppKit drawings and SwiftUI
views. Use it for custom selection cues, active controls and primary chart
series. Native selections keep their platform treatment. `InterfaceStatusTone`
supplies adaptive status colors. Combine a status color with text or a symbol.
Syntax colors, comparison series and explicit user color choices have their
own presentation roles.

`InterfaceFeedback.swift` shares the short loading delay. Native owners
schedule visibility in their existing control slot. SwiftUI archive reviews
use `DelayedActivityIndicator` to keep the header steady. Each operation owns
its Stop action and status text.

DisplayLinkedTransition.swift advances short changes to actual native geometry,
including sidebar movement, Editor Preview and connection-window resizing. Cancellation discards
old callbacks; a feature still decides the settled state and motion preference.
NativeForegroundSnapshot.swift captures bounded visible rows/cards for folder
and pane transitions. Keep native Glass/material containers live instead of
rendering them into snapshots. KeyboardContextMenu.swift anchors a shared native
menu at the current selection without synthesizing a pointer click or changing
the selected files. CollectionSelectionAppearance.swift shares responder-based
active/inactive emphasis across browser surfaces.

These are folders within the same App module, not additional packages. Consult App/README.md and docs/engineering/README.md from the repository root.

`RemoteFileTableView` is the existing SMB/SFTP native input table, moved here
from the SMB row controller. It shares responsive columns, pointer selection,
marquee, delayed name-click Rename and native Cut/Copy/Paste routing. Concrete
rows and sessions retain their callbacks and operation admission; the table
does not read remote data or grant file authority.

`NativeWindowMenu` shares Minimize, Zoom, tab controls and the AppKit window
list. `ToolWindowMenuOwnership` registers the main, Window and Help menus for
the focused tool and restores the browser's exact menu owners on return.
AppKit populates and maintains the registered Window menu automatically;
features do not enumerate extra windows, maintain a second list or replace
native activation actions.

FileUploadReview.swift shares the file/name review, materials, sizing and motion
between SFTP and SMB. Protocol-specific name validation and all upload authority
stay in the concrete connection session; the shared view never writes files.

ToolPageNavigation.swift supplies the native source-list rows and shared sidebar
spacing used by Settings, Help and Drives. Keep feature selections in their
existing owners. Owners that can refuse a row change supply its admission check.
That check, and native field validation, keep the highlight on the current page.
NativeContextMenu.swift projects existing commands into short, relevant groups;
it does not grant a capability or replace the menubar catalog.
ToolWindowCloseMotion.swift is an opt-in exit after a feature accepts a user
close. Pending work and editor/discard decisions stay with their feature owner;
programmatic closure and actual work draining remain native.
Custom keyboard-window subclasses inherit ToolMotionWindow too. Use
performClose for an ordinary user Close/Done action; keep direct close for
feature-owned teardown after work has drained. New presentations use position;
bringing an existing window forward must preserve its user-selected frame.
Hidden-to-visible presentations share a short native window fade, including the
titlebar and material. It retains no window picture. Showing a visible window or cancelling its close does not replay
the entrance. Opening and closing retain independent motion preferences.
Interface-size changes reveal the updated layout once per visible window.
Text uses the selected size and native controls keep focus. Reduced and Off
motion and system Reduce Motion govern this transition too.
The native editor's finishClose is feature-owned teardown after its Save/discard
decision and worker drain. It uses direct close so document owners receive the
native didClose acknowledgement before releasing or retiring the text buffer;
it must not enter the asynchronous user-close fade a second time.

FilenamePrompt.swift provides native name entry and inline validation for local
and remote creation. Callers retain the observed parent and revalidate before
mutation. Local and SFTP Rename share BrowserInlineRenameController instead of
maintaining separate field-editor implementations.

`CommandDiscoveryPresentation` supplies the common browser/editor search panel
and result rows. Its single-column viewport follows actual native scroller
geometry, including enlarged text. It contains no command catalog, callbacks
that write files, stored queries or history. Each feature still owns context,
focus, menu validation, dispatch and dismissal.

`AdaptiveToolColumns.swift` keeps the same child views during column and row
changes. Intrinsic controls measure and place their children in the same
layout pass, so labels and controls occupy their final space together. During
an interface size change the shared window transition handles motion.
Tool-page replacement can use
the existing native compositor crossfade without animating text geometry.
Use one main effect for each change. A comparison that scrolls into place should
use that scroll as its transition; keep page fades for changes in place so
moving labels stay readable.

Interface sizing settles the current page before revealing the resized layout.
Appearance and motion changes settle those same page hosts. Settings, Help and
Drives fade through a compositor handoff that keeps the forms readable.
The source list keeps AppKit’s single-selection highlight. ToolContentMotion
recognizes its own compositor animations by a private marker at
`kCATransition` and removes only the properties it owns, so unrelated
animations can finish.

Use `ToolPageMotionPolicy.detailAnimation` for SwiftUI disclosures, changing
values and progress tracks. It uses the selected effect and motion speed,
including system Reduce Motion. Views using the common disclosure style
already animate the disclosure and can keep the containing form steady.

Window-sized tools keep their forms above the material. Switching Glass and
Solid replaces the backdrop while the same form, text selection and current
field editor stay mounted. Small navigation controls can embed content inside
the glass effect on macOS 26 and later and follow its adaptive appearance.

FileKindText.swift and FileOpeningSymbol.swift share filename-kind labels and
finite native-opening image variants across local/server rows. Cues follow the
existing opening preferences and each connection's edit scope; they never grant
Open or query a file body. Remote preference repaint uses only the bounded loaded
metadata cache. FileSizeText also handles unsigned remote observations without
narrowing overflow and uses the same zero-byte wording as local rows.
