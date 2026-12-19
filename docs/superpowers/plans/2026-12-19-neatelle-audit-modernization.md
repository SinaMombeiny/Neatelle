# Neatelle Audit, Modernization & Optimization Plan

> **For agentic workers:** Execute task-by-task, checking each box. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Make Neatelle measurably faster, lighter and cleaner without changing any UI, feature or behavior.

**Architecture:** SwiftPM package with a portable C++23 core (`NeatelleCore`) and a SwiftUI/AppKit presentation layer (`NeatelleUI`). All new logic goes into the C++ core; Swift stays presentation-only.

**Spec:** User request in session (C++-first, memory/CPU reduction, cleanup, modernization, zero feature loss).

## Global Constraints

- Preserve every feature, shortcut, animation and both light/dark appearances.
- No new third-party dependencies.
- C++ logic lives in `Sources/NeatelleCore`; Swift only for UI/presentation.
- Every optimization must be backed by a before/after measurement.
- Existing on-disk data format (`Notes/*.json`, `Preferences.json`, `PinnedNotes.txt`, `ActiveNote.txt`) must stay compatible.
- Do not touch the user's uncommitted work except where a task explicitly fixes a bug in it (storage-directory cache invalidation).

## Measured Baseline (this machine, release build)

| Metric | Value |
| --- | --- |
| `initialize()` 40 notes × 4 KB | 1.6 ms |
| `initialize()` 400 notes × 4 KB | 14.6 ms |
| `initialize()` 2000 notes × 4 KB | 80.1 ms |
| `save()` 64 KB note | **35.8 ms** (blocks global mutex) |
| `parseMarkdownDoc` 400 paragraphs | 0.25 ms |
| `serializeMarkdownDoc` 400 paragraphs | 0.26 ms |
| `syntaxSpans` 2000-line Swift block | 1.0 ms |
| `lineIndentationColumnsInRange` 2 KB of 256 KB | 0.28 ms |
| `notesList()` 2000 notes | 0.68 ms |
| Launch → core initialized | 56 ms |
| Idle physical footprint | 89–119 MB (median TBD) |
| App bundle | 4.8 MB |

Benchmark harness: compiled ad hoc from `Sources/NeatelleCore/*.cpp` (script kept outside the repo).

## Audit Findings

1. **Autosave blocks the whole core.** `saveDocumentLocked()` writes three files with `F_FULLFSYNC` while holding `documentMutex`; every UI read stalls up to ~36 ms every 800 ms while typing.
2. **Redundant mirror writes.** `Document.json` and `ActiveNote.txt` are rewritten (with full sync) on every save although they change rarely.
3. **Startup rescans notes.** Latest-note selection reads each file inside a `max_element` comparator; trash purge re-reads all trashed notes at every `deletedNotesList()` call.
4. **Per-keystroke sidebar rebuild.** Every typing pause rebuilds all note summaries (2000 × 3 Swift strings at 2000 notes) for a change that only affects the active note.
5. **Range helper scans the whole document.** `lineIndentationColumnsInRange` computes indentation for every line, then throws most away.
6. **Serializer repeats offset walks.** `serializeMarkdownDocWithCodeBlocks` creates a fresh `ForwardByteOffsets` (O(n) each) per segment and scans all spans per segment.
7. **Dead code.** `NeatelleCore::titleString()` and `NeatelleCore::undoLevelLimit()` are unreferenced (verified across Swift, tests, C++).
8. **Duplicated JSON parsing.** Hand-rolled key/string/number parsing exists twice (`NeatelleCore.cpp`, `NeatelleUpdater.cpp`).
9. **Broken Swift test target.** It did not compile with the current toolchain (`String(std.string)` overload not visible in SwiftPM explicit-module test builds). Fixed already with `String(describing:)`; CI never ran it.
10. **Version metadata drift.** README/CI say macOS 13, `Package.swift` and `package-app.sh` say 14.
11. **Stale test expectation.** `paragraphSpacing` default is 3, test asserted 8 (fixed).
12. **Cached storage path never invalidated.** Working-tree change broke re-initialization with a different `HOME` (fixed with `invalidateStorageDirectory()` in `shutdown()`).

## Review Focus

- Interleaving a save with concurrent reads must never expose half-written state or deadlock.
- Autosave failure must keep retrying and never lose the dirty flag.
- Sidebar ordering/pinning/preview must stay identical after targeted refresh.
- UTF-16 vs byte offsets must stay correct for Persian/emoji text in every new range helper.
- Trash expiry (30 days) must still purge exactly as before.

---

### Task 1: Unblock the UI from autosave I/O

**Files:** Modify `Sources/NeatelleCore/NeatelleCore.cpp`.

- [ ] Add a document/preferences generation counter bumped by every mutation; autosave snapshots `{json payloads, note id, generation}` under the lock.
- [ ] Perform all file writes (note file, `Document.json`, `ActiveNote.txt`) outside `documentMutex`; re-lock to mark clean only if the generation is unchanged.
- [ ] Use `fsync` instead of `F_FULLFSYNC` for the note file (atomic rename keeps consistency); skip `Document.json`/`ActiveNote.txt` writes when their content is unchanged.
- [ ] Keep failure semantics: dirty stays set, retry after `autosaveDelay`.
- [ ] Run `swift run NeatelleCoreCppTests` and `swift test`; re-run the save benchmark.

### Task 2: Startup and trash scaling

**Files:** Modify `Sources/NeatelleCore/NeatelleCore.cpp`.

- [ ] Pick the latest note by reading each file once (compute `{path, modifiedAt}`), in both `initialize()` and `deleteNote()`.
- [ ] Purge expired trash at initialize and at most once per hour from `deletedNotesList()`; keep 30-day retention.
- [ ] Benchmark 40/400/2000 notes and confirm `initialize()` improves.

### Task 3: Targeted sidebar refresh

**Files:** Modify `Sources/NeatelleCore/include/NeatelleCore.hpp`, `NeatelleCore.cpp`, `Sources/NeatelleUI/main.swift`.

- [ ] Add `NoteSummaryItem activeNoteSummary()` returning the active note's cached summary (with pinned/active flags).
- [ ] In `scheduleNotesRefresh()` replace the full `notesList()` rebuild with in-place replacement of the matching row (keep full refreshes everywhere else).
- [ ] Verify note ordering, pin state and previews in the UI by inspection + build.

### Task 4: Range-scoped indentation scan

**Files:** Modify `Sources/NeatelleCore/Markdown.cpp`.

- [ ] `lineIndentationColumnsInRange` walks only lines overlapping `[start, start+length)`.
- [ ] Add a C++ test asserting identical output to the full scan for a sample (existing test uses range 10..16).
- [ ] Benchmark 2 KB range in a 256 KB block.

### Task 5: Single-pass serializer offsets

**Files:** Modify `Sources/NeatelleCore/Markdown.cpp`.

- [ ] Reuse one monotonic `ForwardByteOffsets` across segments in `serializeMarkdownDocWithCodeBlocks`; bin spans once instead of scanning all spans per segment.
- [ ] Add a round-trip C++ test with multiple code blocks, then benchmark.

### Task 6: Cleanup, consolidation, modernization

**Files:** `NeatelleCore.hpp`, `NeatelleCore.cpp`, `NeatelleUpdater.cpp`, new `Sources/NeatelleCore/JsonSupport.hpp`, `Package.swift` (no), `.github/workflows/ci.yml`, `README.md`, `Scripts/package-app.sh`, `.github/workflows/build-release.yml`.

- [ ] Remove `titleString()` and `undoLevelLimit()` (verified unused).
- [ ] Move shared JSON scalar helpers into an internal `JsonSupport.hpp` used by core and updater.
- [ ] Replace the temporary-string `snprintf` hot-thread formatting with a plain `std::string`.
- [ ] Unify macOS deployment metadata on 14.0 (README, release workflow vtool/LSMinimumSystemVersion, package script already 14.0).
- [ ] Add `swift test` to CI.
- [ ] Make `Scripts/package-app.sh` executable.

### Task 7: Full verification

- [x] `swift build` (debug) and `swift build -c release`.
- [x] `swift run NeatelleCoreCppTests`, `swift test`.
- [x] Benchmark table before/after; 3× idle footprint medians; launch-to-ready.
- [ ] Manual smoke of the packaged app (launch, edit, sidebar, code block) with isolated data directory.

## Results (2026-12-19)

| Metric | Before | After |
| --- | --- | --- |
| `save()` 64 KB note | 35.8 ms (global lock held) | **1.0 ms** (lock released during I/O) |
| read during save | blocked | **returns immediately** (tested) |
| `serializeMarkdownDocWithCodeBlocks` 120 blocks | 2.2 ms | **0.126 ms** |
| `lineIndentationColumnsInRange` 2 KB of 256 KB | 0.39 ms | 0.377 ms |
| `deletedNotesList()` (post-init) | 0.07 ms + full trash rescan | 0.006 ms, rescan throttled hourly |
| `initialize()` 2000 notes | 80.1 ms | 72–82 ms (noise; single-read selection) |
| launch → core ready | 56–67 ms | 47–56 ms (noisy) |
| idle footprint | 102–119 MB | 102–120 MB (unchanged within noise) |
| RSS | 173–192 MB | 174–197 MB (unchanged within noise) |

Idle memory is dominated by AppKit/SwiftUI framework pages and the window's
IOSurface, not app-owned heap, so no honest idle-RAM win could be claimed.
Transient per-keystroke work dropped substantially (serializer 17×, no full
sidebar rebuild, no full-trash rescan, no per-line indentation vector).

Verification: 12 C++ test groups pass, 4 Swift tests pass, debug and release
builds succeed. Manual UI smoke is left to the human partner (requires clicks).

### Independent review

A fresh-context review of the whole branch found no critical issues and two
important ones (save-plan write ordering; missing retry wake-up), both fixed
in 7c0db66 with the suite green afterwards.

Deferred minors (recorded, not fixed):
- `prepareSaveLocked` reads `Document.json`/`ActiveNote.txt` under the lock to
  decide mirror writes; page-cached, microseconds, but could compare against
  in-memory copies instead.
- Serializer tie order for overlapping same-kind spans differs from the old
  implementation (unreachable through the parser or the attribute adapter;
  fuzzed byte-identical otherwise).
- The editor's full `ensureLayout` after a full style pass (from the wip
  commit) may be costly on very long notes; needs GUI measurement.
- The cached font-family list in settings is captured once per sheet.

