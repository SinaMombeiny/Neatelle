# Deeper Launch Optimization Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Make core startup read only the active note, preferences, and pin metadata, then build note summaries and trash metadata on a background thread after the window appears.

**Architecture:** Add an explicit background library-load API to the C++ core. `initialize()` only resolves and loads the active note and settings; a background worker scans remaining notes and Recently Deleted, purges expired trash, and merges results under `documentMutex` without overwriting mutations/tombstones made while the scan runs. Swift triggers the load after the first frame and polls the loaded flag on the main actor before refreshing its cached lists.

**Tech Stack:** C++23 core (`NeatelleCore`), SwiftUI/AppKit presentation layer, existing SwiftPM test targets.

**Spec:** User-approved deeper launch option from the current conversation.

## Global Constraints

- Preserve existing on-disk format and note ordering.
- Active note content and preferences must still be available synchronously after `initialize()`.
- Notes created, renamed, deleted, restored, edited, or permanently deleted during the background scan must not be overwritten or resurrected.
- Expired trash must still be purged at startup.
- Keep the existing C++ test concurrency hooks and add deterministic coverage for the library-load merge.

## Review Focus

- Opening the notes sidebar before the background load completes must not trigger synchronous disk scans or drop mutations.
- A note deleted while the scan is in flight must not be re-added from stale scan results.
- A trash entry restored or permanently deleted while the scan is in flight must not reappear.
- Shutdown/relaunch while a library scan is running must join the worker cleanly and reset load state.

---

### Task 1: Deferred core library loading with race-safe merge

**Files:**
- Modify: `Sources/NeatelleCore/include/NeatelleCore.hpp`
- Modify: `Sources/NeatelleCore/NeatelleCore.cpp`
- Test: `Tests/NeatelleCoreCppTests/CoreBehaviorTests.cpp`
- Test: `Tests/NeatelleCoreTests/AutosaveTests.swift`

**Interfaces:**
- Add public core APIs:
  - `void startLibraryLoad();`
  - `bool isLibraryLoaded();`
  - `void waitForLibraryLoad();`
- Add internal deleted-summary cache and tombstone sets guarded by `documentMutex`.
- Add test hooks in `NeatelleCore::Testing`: `setLibraryLoadGate(bool)`, `releaseLibraryLoadGate()`, `libraryLoadGateWasReached()`.

- [x] **Step 1: Write failing C++ tests**

Add tests to `CoreBehaviorTests.cpp`:
- `testInitializeDefersLibraryLoad`: seed active note A plus note B and trash T; call `initialize()`; assert `!isLibraryLoaded()`, `bodyString()` is A, `notesList()` contains only A, `deletedNotesList()` is empty; call `startLibraryLoad(); waitForLibraryLoad();`; assert `isLibraryLoaded()`, notes contain A and B, trash contains T.
- `testLibraryLoadPreservesConcurrentMutations`: seed active A, notes B/C, trash T/T2; arm `setLibraryLoadGate(true)`, call `startLibraryLoad()`, wait for `libraryLoadGateWasReached()`; while blocked: edit A, rename C, delete B, permanently delete T, restore T2; release gate and wait; assert A summary reflects edits, C has renamed title, B absent from notes and present in trash, T and T2 absent from trash, T2 is active in notes, and `diagnostics().deletedNotesCount == 1`.
- Update `testTrashExpiry` and `testJsonKeysInsideBodyAreIgnored` to call `startLibraryLoad(); waitForLibraryLoad();` before checking `deletedNotesList()`.

- [x] **Step 2: Run C++ tests to verify failure**

Run: `swift run NeatelleCoreCppTests`
Expected: compile fails because new library-load APIs do not exist.

- [x] **Step 3: Implement deferred load in `NeatelleCore.cpp`**

- Add atomic library-load state (`idle`, `loading`, `loaded`), worker thread, stop flag, and merge test gate.
- Change `initialize()` to skip note-directory enumeration, trash scanning, and `rebuildSummaryCacheLocked()`; populate only the active note summary and cached size. Keep pinned notes, active note resolution, legacy fallback, preferences, migration, and autosave initialization.
- Implement `startLibraryLoad()` to spawn one background thread; worker scans notes (skipping the initial active ID) and trash without `documentMutex`, removes expired trash files, then locks and merges:
  - skip note IDs tombstoned by deletes, and preserve existing summary/size entries;
  - insert missing scanned summaries with current active/pinned flags;
  - skip trash IDs restored/permanently deleted, and skip IDs already in `deletedSummaryCache`;
  - ensure the active summary is current after merge.
- Replace synchronous `deletedNotesList()` scanning with a sorted cache read. Replace trash counters with cached deleted-summary helpers used by `deleteNote`, `restoreNote`, and `permanentlyDeleteNote`. Add note/trash tombstones cleared on initialize/shutdown.
- Remove obsolete synchronous trash purge helpers and `rebuildSummaryCacheLocked` if unused.
- Implement `isLibraryLoaded()` and `waitForLibraryLoad()` (starts load if idle, waits until loaded).
- Extend `shutdown()` to stop and join the library worker and clear deleted summaries/tombstones.
- Add background worker completion log.

- [x] **Step 4: Run C++ tests to verify pass**

Run: `swift run NeatelleCoreCppTests`
Expected: `All NeatelleCore C++ tests passed.`

- [x] **Step 5: Update Swift core integration test**

In `AutosaveTests.testCreatingAndSelectingNotesKeepsEachDocumentIndependent`, call `NeatelleCore.startLibraryLoad()` and `NeatelleCore.waitForLibraryLoad()` before checking `notesList()`.

### Task 2: Trigger background load from Swift UI after first frame

**Files:**
- Modify: `Sources/NeatelleUI/main.swift`

**Interfaces:**
- Consumes: `NeatelleCore.startLibraryLoad()`, `NeatelleCore.isLibraryLoaded()`.
- Produces: async `scheduleLibraryLoad(delayMilliseconds:)`; `hasLoadedLibrary` reflects core loaded state rather than merely a UI refresh.

- [x] **Step 1: Replace synchronous deferred refresh**

- Keep `.onAppear` calling `loadCurrentNote(refreshLibrary: false)` and schedule library load after 120 ms.
- Implement `scheduleLibraryLoad(delayMilliseconds:)` as a `@MainActor` task: optionally sleep, call `startLibraryLoad()`, poll `isLibraryLoaded()` every 15 ms while respecting cancellation, then call `refreshNotes()` and set `hasLoadedLibrary = true`.
- On `showsNotes == true` or `showingRecentlyDeleted == true` before load completes, cancel any delayed task and run `scheduleLibraryLoad(delayMilliseconds: 0)` instead of blocking.
- Remove `hasLoadedLibrary = true` from `refreshNotes()`; it is set only after core reports loaded.
- On `showingRecentlyDeleted == true` when loaded, call cheap cached `refreshDeletedNotes()`.
- Keep cancellation on `.onDisappear`.

- [x] **Step 2: Verify build, Swift tests, and C++ tests**

Run: `swift build --product Neatelle`
Run: `swift test`
Run: `swift run NeatelleCoreCppTests`
Expected: build succeeds, `4/4` Swift tests pass, all C++ tests pass.

- [x] **Step 3: Package and verify release app**

Run: `CI=true ./Scripts/package-app.sh release`
Run: `codesign --verify --deep --strict --verbose=2 dist/Neatelle.app`
Expected: `Created .../dist/Neatelle.app` and valid signature.
