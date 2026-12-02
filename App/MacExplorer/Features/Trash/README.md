# Trash in Traverse

The Trash sidebar item opens the macOS Home Trash and the history of moves
recorded by Traverse. Move to Trash uses macOS `FileManager.trashItem`.

In editions with Home Trash access, the Home Trash tab shows immediate
entries and recorded dates where macOS reports them. Open it in Finder for
Put Back and Empty Trash. Trash on other volumes is outside this list.
Moved with Traverse offers Restore for a checked original or group when
the operation record supports it. The sidebar icon can represent top-level
items, enclosed files or logical size. The three thresholds and their icons
are shown in Settings under Operations.

| Source | Responsibility |
| --- | --- |
| `BrowserOwnedTrash.swift` | Browser-owned window, passive inspection, stale-result rejection and coordinator-backed actions |
| `OwnedTrashWindow.swift` | Native chrome, sizing, motion, columns and group selection |
| `TrashIndicator.swift` | Bounded Home Trash fullness, artwork and appearance settings |
| `OwnedTrashPresentation.swift` | Display values without filesystem authority |
| `OwnedTrashDeletionReview.swift` | Explicit whole-group irreversible-action review |
| `OwnedTrashFeature.swift` | Application edition and operation admission |
| `Packages/ExplorerKit/Sources/FileOperations/OwnedTrashManagement.swift` | UI-free catalog projection, exact-operation Restore and guarded permanent Delete |

Opening the tool reads metadata. Each mutation revalidates the current
object through the operation engine. Closing cancels inspection. An admitted
mutation retains its worker and access until completion. Restore uses the
operation's Undo contract and refuses occupied names. Permanent Delete is a
separate, edition-gated action with an explicit review and a revision-bound,
one-use plan.

Partial or uncertain groups remain reviewable. New native records cannot lend
inverse authority to old uncertain history. Content, object identity, required
metadata and documented macOS protection properties remain checked. Retiring
editor or recovery copies is a separate operation; unrelated Finder Trash items
must remain untouched.

Reuse the engine tests and existing owned-Trash native flow for relevant
changes. See [file-operation contracts](../../../../docs/FILE_OPERATIONS.md) and
the [engineering guide](../../../../docs/engineering/README.md). A generated
fixture check does not establish installed sandbox or OS Trash behavior.
