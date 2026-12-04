# ExplorerKit

The existing Swift package supplies reusable behavior independently of native UI.
`Package.swift` is the module/dependency authority; macOS 15 is the declared floor.

| Source module | Purpose |
| --- | --- |
| ExplorerCore | Item/location identity, navigation/workspace and shared values |
| FileOperations | Preflight, execution, durable SQLite/journal history, recovery and Undo |
| ArchiveStorage | Bounded ZIP/TAR reading, extraction, streaming authoring and member mutation |
| LocalStorage | Lean local platform adapters, volumes, keychain/download disk primitives, editor and transfer support |
| DiskImages | Detached raw/APFS/ext4/FAT/exFAT/HFS/VHD/QCOW2/UDIF image inspection, conversion, repair and resize |
| GitStorage | Bounded local Git repository discovery, revision trees, index editing and file history |
| CloudStorage | Cloud provider sessions (Google Drive, OneDrive, Dropbox, S3/R2/B2/Wasabi/Spaces, WebDAV/Nextcloud/ownCloud/OpenCloud, Seafile, kDrive, pCloud, Koofr) and shared `ProviderSessionSlot`, `ProviderIntentJournal`, `ProviderTransferSpool`, and `BoundedProviderHTTPS` foundations |
| NetworkStorage | SFTP/SMB browser sessions, connection workspaces, remote downloads/uploads and nearby network discovery |
| BoundedArchiveCodecs | Bounded system zlib/libbz2 streams, shared descriptor checks and charged codec memory; no path/publication authority |
| Search | Filename/metadata queries and cancellation |
| StorageAnalysis | Scanner protocol, stored results, classification and queries |
| FileMemory | Private names, native references, continuity and durable Forget |
| DirectUpdates | Direct-distribution update policy |
| SSHConfiguration | Explicit SSH configuration parsing and import contracts |
| DriveHealthNative | Canonical native health acquisition and bounded wire codec shared by the existing worker and service |
| DriveHealthWorker | Inherited read-only health-worker entry point |
| DriveHealthXPCService | Direct-distribution service entry point; its separate role/signature policy lives in app composition and distribution |
| RetainedColdProbe | Existing bounded subprocess helper for retained-state tests; not another app or operation engine |

`ArchiveFilename` in ExplorerCore is the common filename-only identity for
archive wrappers and aliases, including compound extensions. LocalStorage,
FileOperations and app presentation use it without inferring operation support
from a name. The reader still validates bytes; each mutation keeps its own
format and protection admission.

`FileOperations/FolderComparison.swift` enumerates local folder metadata and
retains observations used to validate a selected text diff or missing-file copy.
`GitStorage` handles repository discovery, revision trees, index and file
history. Its bounded Git commands use a temporary view of the local object
store. The browser and editor decide when to request file text, then use the
same data reader for the chosen source. `GitIndexEdit` owns the index lock and
checks the checkout again at publication. `GitIndexTextChange` checks the exact
text and line ranges before replacing one block. Use `python3 -B tools/dev.py test --test-product GitStorageTests`
and `FolderComparisonTests` for focused changes.

Matching suites live in `Tests/`; `NameStoreFaultSupport` supports existing storage
fault tests. New regression tests should live with the affected module and reuse
its fixtures. Do not create another copied package to test normal changes.

Local archive production lives in `ArchiveStorage` (`ZIPCreation*`, `ZIPMember*` and
`TARCreation.swift`). ZIP and the portable TAR writer share a
checked input inventory and the existing `FileOperations` staged creation/Undo
protocol. TAR has its own explicit format/policy admission; ZIP qualification
does not authorize it. Reading and explicit extraction remain in the ZIP/TAR
reader and extraction files, with separate received-data protection policies.
Archive authoring uses the separately qualified native contracts. Plain and
prepared gzip/bzip2 TAR member changes are available in the direct edition
starting in 0.3.0.
`TARMemberMutation` seals the requested change, `TARMutationLayout`
checks its namespace and limits, and `TARMemberMutationWriter` streams it without
unpacking an editable tree. `TARMemberHeader` preserves unrelated metadata,
including local PAX fields. Text edits use this same writer. Compressed creation
and rewriting use the shared bounded system codecs and a fresh complete decode
check. Original updates have separately admitted v18 (TAR), v19 (gzip) and v20
(bzip2) records; ZIP v13 cannot authorize their Undo. Each format keeps its own
explicit application admission. Signed operation checks do not establish
packaged-app acceptance or qualify external promises and sandboxed editions.
The [roadmap](../../docs/ROADMAP.md) distinguishes shipped behavior, qualified
work and future plans. Edition admission remains in application composition.

`FileOperationTestFixtures` supplies the ordinary generated root for recovery,
native-metadata and copy-security checks. Normal suite runs create disposable
fixtures beneath the checkout without extra environment configuration.

From the repository root, use `python3 -B tools/dev.py test --test-product <TargetTests>`
(for example `CloudStorageTests`, `NetworkStorageTests`, `ArchiveStorageTests`, `GitStorageTests`,
`DiskImagesTests`, `FileOperationsTests`, or `LocalStorageTests`) or `--filter <SuiteName>`.
The wrapper keeps build/cache/test state under the checkout. Broader suite runs
belong at integration/release or when a changed dependency warrants them.
`--configuration release` uses the stable optimized cache. Retained-analysis
fault/pause/snapshot tests require Debug-only helpers and are compiled only in
Debug; ordinary hook-free cases remain available in both configurations. Do not
add those injection controls to production merely to compile a Release test.
Native-helper, device and isolated crash cases keep their explicit runtime
requirements; a filtered test run does not exercise them automatically.
Keep UI imports out of these modules; keep content processing and access policies
explicit. Root README and the engineering guide own the current workflow.

Shared SMB/SFTP working-space lifetime lives in `NetworkStorage` (with shared keychain, download-disk and workspace identity primitives in `LocalStorage`). Explicit Connect
can prepare its versioned shared graph and retire only proven inactive clean
Original metadata. Retained editor bodies and journals have separate ownership;
releasing listing storage must not remove them. Format3 permits64 small bodies
within the existing30 MiB budget, with at most eight distinct references per
editor record and eight active spools. Older formats retain their old bounds and
older writers refuse format3. Passive startup never performs that migration.

`RemoteDirectoryFind` is a bounded current-folder metadata projection over the
existing SFTP/SMB catalogs. Typed results bind an opaque query to the original
read revision; filtered pages retain original observation IDs for actions. Query
text stays in memory, never diagnostics or the catalog. A query deadline is a
request refusal, not a reason to disconnect an authenticated session.
