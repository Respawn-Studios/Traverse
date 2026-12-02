# Drives

`DriveManagement.swift` owns one Drives window, topology selection and reader
lifetime. `DriveWorkspaceView.swift` and `DriveWorkspacePage.swift` compose
Overview, Volumes & Protection, Drive Health, Benchmark and Storage Analysis.
Device selection is independent of disclosure. Selecting or refreshing topology
starts neither a benchmark nor a storage scan.

The Analysis page lists the existing at-most-two saved single-root metadata
observations through the recorded-analysis owner's passive index inspection.
Complete/partial, observation time and metadata scope are historical facts.
Opening a row carries its exact catalog ID into a cache-only request, obtains
fresh folder access, and rechecks the retained root identity. A removed or
changed record, denied access, or unavailable index produces an explicit
unavailable state and never starts a scan. The list refreshes when the page
opens and after saved-analysis publication, Forget or repair; it creates no
separate scanner, result copy or persistence store.

`DriveControls.swift` and `DriveProtectionStore.swift` retain application-level
protection. Platform discovery and actions belong to LocalStorage and the
application volume coordinator. Product capability policy controls admission;
a visible page or selected device grants no mutation or hardware access.

## Volume creation

`APFSVolumeCreationView.swift` presents an explicit Add Volume review and a Disk
Utility handoff where in-app creation is unavailable. The handoff does not
select a device or submit a Disk Utility operation.
Volumes & Protection also offers a manual Disk Utility handoff for formatting
or partitioning. It passes no selected target or command to Disk Utility.

**Rename Volume…** is available for a supported mounted APFS disk image in
local Preview and Development. `LocalStorage.APFSVolumeLabel` checks the
selected image volume and sets the label through the held mount descriptor.
The coordinator checks drive protection and waits for file activity to clear
before authorizing it. This action preserves the filesystem and its contents.

`LocalStorage.APFSVolumeCreation` seals one ordinary external/image APFS
container, validates the name and observed shared space, revalidates the selected
attachment and existing members, and reconciles the exact result. Sandboxed
parents refuse in-app creation at the backend; the common product policy holds
that operation. There is no erase, partition or privilege-helper fallback.
A checked unchanged layout and an uncertain layout are different outcomes.

`NativeAPFSRequestPermission` shares Add and Format submission tracking.
The native callback records submission before queuing any UI update. Cancel
and dismissal can withdraw a check only before that boundary; submitted work
keeps its owner until the terminal result. Format also requires its exact
drained activity token and current protection through the same component.

`LocalStorage.APFSVolumeFormat` targets one APFS member and preserves the
container and sibling volumes. The generated-image check binds its own backing
file and device graph, adds one member, erases that member and checks the
sibling marker. A fresh app process verifies the retained completion before
normal detach. Recording completion requires a successful native exit,
reconciliation of the replacement volume and acknowledgement of the terminal
record. If the app restarts with only the intent, the outcome stays unresolved.

`APFSAttachedImageWitness` and the v3 record define a separate ordinary-image
source path. Its narrow input is an already attached, local, writable, regular
read/write `.dmg` owned by the current user, with no reported encryption,
shadow or system-image mapping. Preparation binds the exact backing file,
outer IOMedia and selected mounted APFS leaf; launch rechecks the file and
native identities. The Format sheet requires an exact selected volume and
typed name. Its App owner reloads drive protection, reserves the existing
volume barrier, records durable intent while private-state admission is open,
then closes file admission and drains readers. It rereads the same saved
protection policy after drain; the backend reobserves the selected APFS members;
the utility-queue launch gate checks that policy once more.
Open text documents stay open and block the request; a missing
or unreadable saved job also blocks it. One private `native-drive-job-v1.json`
slot stores the active request or latest terminal outcome, with no drive
history or Undo. An uncertain or interrupted request stays globally blocked.

The ordinary Format action stays disabled. Its attachment lookup requires
positive read/write-image and non-system-image properties from
`hdiutil info -plist`. The generated proof has its own exact fixture identity
when an attachment omits those properties. Drives offers a manual Disk Utility
handoff for ordinary formatting.

## File benchmark

`DriveBenchmark.swift` uses `LocalStorage.DriveFileBenchmark` for an explicit
folder-based workload. The core seals the chosen directory, uses one private
scratch namespace, verifies generated data and reports cache and flush settings
and guarded cleanup. Compact 16 MiB, Quick 64 MiB, Standard 256 MiB and Extended
1 GiB workloads have a cooperative 180-second ceiling. Stop, close and Quit keep
the worker and access until blocking calls return and cleanup settles.

Use Browser Folder can select an already-listed location on the chosen drive.
The folder picker and this shortcut both check the exact directory before Run
becomes available. The preparation and test worker suppress automatic cloud
downloads while they use the folder.

The application admits one exclusive workload and checks physical-group
protection and device identity. Sequential workloads offer 256 KiB, 1 MiB
(default) and 4 MiB blocks. Random workloads use 4 KiB or 16 KiB blocks at
queue depth one, with a file-sized preparation pass outside the timed phases.
Normal caching and a per-file `F_NOCACHE` attempt both use the same guarded
file. Results record the requested cache mode, actual cache and flush outcome,
phase rates, IOPS and block latency.

Measurement details also show a fixed nine-range I/O latency histogram for the
already measured write and read block calls. The ranges double from under
0.125 ms to 16 ms or more; counts sum to completed calls. An incomplete run or
invalid timing shows an unavailable state instead of a distribution. The
histogram does not add I/O. Individual copied reports use v3 JSON and include
the validated bounds and counts, plus the same distribution in their text
summary. P50/P95/P99 labels identify the histogram range containing each
nearest-rank observed call; they add no new measurement and appear in the
copied text summary. The v3 JSON retains its existing distribution fields.
The final range has no upper bound (`null` in JSON). Quick Mix keeps
its v1 envelope with the separate v3 sequential and random reports inside it.

Quick Mix is one explicit click after folder selection. It runs a fixed 64 MiB
sequential 1 MiB workload, waits for that run's guarded cleanup, then runs a
16 MiB random 4 KiB QD1 workload with the same requested cache setting. Random
preparation writes another 16 MiB outside its measured phases. One operation
owner and access lease span both stages. Stop or close cancellation prevents
the second stage from starting, while Quit waits for the active owner to drain;
a failed or unclean first stage also stops the suite. Selected-drive identity
and protection are checked again before the random stage. Each attempted stage
remains an individual measured history entry, and
the suite view reports only per-stage rates. No aggregate speed is inferred.

At most eight individual results remain in session memory. Copy Results produces
individual or paired text/versioned JSON without volume names, filesystem
identifiers or recovery paths. A paired result with no second stage states that
the random run was not started.
Partial/failed runs keep byte/time facts without aggregate speed claims.
`DriveBenchmarkComparison.swift` admits completed runs with matching workload,
block/test/preparation size, requested cache mode, and actual cache and flush
outcomes. Repeat automatically pairs results from the same selected volume.
An explicit comparison can choose a recorded result from another volume and
shows both source names. The paired view uses session history only.
Two complete Quick Mix suites can also be compared as a pair when both named
stages independently pass those exact-match rules. Sequential rates stay MB/s,
random 4 KiB rates stay IOPS, and the four phase changes are shown separately.
An incomplete suite, stale history partner or mismatched cache/flush outcome
does not become a suite comparison. This is a session-only projection of the
same retained results; it starts no additional workload.

## Read-only health

`DriveDetails.swift` owns explicit checks through `DriveHealthSession` and the
selected helper/service transport. Native acquisition and the bounded wire codec
are shared with the independently configured direct-distribution XPC service.
Reader/signature, edition and device admission remain separate checks.

Live is opt-in and internal-only at both scheduler and request entry. A missing
opt-in stays Off despite an older saved Live value. The shared card and benchmark
use one reader: reads never overlap or queue catch-up. Visible intervals are
1, 2, 5, 10, 30 or 60 seconds; hidden, minimized, sleeping, closing and quiescent
windows admit no new reads. Denied, unsupported or uncertain outcomes pause
retry, and an earlier reading remains visibly dated. The trend retains at most
300 readings in memory. An uncertain-cleanup fence prevents premature reuse.

`NVMeHealthReadings.swift` presents documented temperature, spare, endurance and
ten exact 128-bit lifetime counters from the same 512-byte response. Invalid or
unreported values do not become healthy readings. No serial/Identify request,
reserved-tail parsing, SMART enable, self-test or raw-disk write is added.
Device/enclosure compatibility, sandbox access and installed helper behavior
require their own validation; an unsupported external attachment proves no
positive external SMART support.

Use existing package/native flows and the
[engineering guide](../../../../docs/engineering/README.md). Tests must retain
actual read/drain, stale-result and scratch-cleanup boundaries.
