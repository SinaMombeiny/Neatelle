# Faster Launch (Low-Risk) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Keep the notes sidebar and Recently Deleted data off the initial window-appearance path without changing behavior.

**Architecture:** Leave the C++ core startup untouched. In `ContentView`, load only the active note state on first appearance, then load the library data after the first frame or immediately when the notes sidebar opens. Existing mutation paths keep the sidebar fresh afterward.

**Tech Stack:** SwiftUI, macOS AppKit, existing `NeatelleCore` APIs.

**Spec:** Low-risk launch option approved by the user in the current session.

## Global Constraints

- Do not change core startup, storage format, or note-list ordering.
- Active note content must still render immediately on launch.
- Notes and Recently Deleted must be populated before the user can interact with them.
- Keep the change confined to `Sources/NeatelleUI/main.swift`.

## Review Focus

- Opening the notes sidebar before the deferred load fires must still show the full list.
- A newly created/deleted/restored note must still refresh the visible lists.
- Cancelling the deferred task when the window disappears must not crash or leave stale state.

---

### Task 1: Defer sidebar and deleted-note loading

**Files:**
- Modify: `Sources/NeatelleUI/main.swift`

**Interfaces:**
- Consumes: existing `refreshNotes()`, `refreshDeletedNotes()`, `loadCurrentNote()`, `showsNotes`.
- Produces: `loadCurrentNote(refreshLibrary: Bool = true)` and deferred library-load helpers.

- [x] **Step 1: Add launch-loading state and split initial load**

Add `@State private var startupLibraryTask: Task<Void, Never>?` and
`@State private var hasLoadedLibrary = false`. Change `loadCurrentNote` to accept
`refreshLibrary: Bool = true`; only refresh when true. Set `hasLoadedLibrary = true`
at the end of `refreshNotes()`.

- [x] **Step 2: Defer initial library refresh**

In `.onAppear`, call `loadCurrentNote(refreshLibrary: false)` and schedule a
main-actor task sleeping 120 ms before calling `refreshNotes()` once. Cancel that
task when the sidebar opens or the view disappears.

- [x] **Step 3: Load on demand when the sidebar opens**

In `.onChange(of: showsNotes)`, when it becomes true, cancel the deferred task
and call `loadLibraryIfNeeded()`, which refreshes once if not loaded yet. In
`.onChange(of: showingRecentlyDeleted)`, refresh deleted notes when it becomes
true.

- [x] **Step 4: Verify**

Run `swift build --product Neatelle`, `swift test`, `swift run NeatelleCoreCppTests`,
and `CI=true ./Scripts/package-app.sh release`. Confirm the release app is rebuilt
and code-signed.
