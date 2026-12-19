# Neatelle
<img width="2398" height="1508" alt="Neatelle" src="https://github.com/user-attachments/assets/c1a92064-76e3-4d42-bdc5-4bb01e3214e9" />




A fast, minimal native notes app for macOS built with **SwiftUI** and a **C++23** core.

I built the core engine (`NeatelleCore`) in C++ to keep memory usage low and performance native on macOS, and so I can compile the same core natively for **Windows** and **Linux** in the future.

## Features

- **Distraction-free editor:** Live Markdown formatting for headings, lists, links, inline monostyled text, and syntax-highlighted code blocks.
- **Notes & trash management:** Pin important notes, rename or switch notes from the sidebar, and recover deleted notes from Recently Deleted (kept for 30 days).
- **Custom typography:** Comes with **STIX Two Text** bundled in the app, plus settings for font family, size, line spacing, paragraph spacing, editor width, text alignment, and System / Light / Dark appearance.
- **Automatic updates:** Checks GitHub Releases silently on launch (or anytime via **Neatelle → Check for Updates...**) and installs updates from `Neatelle-<version>-MacOS.pkg`.
- **Built-in diagnostics:** Inspect live memory usage, thread count, and core storage stats in **Window → Diagnostic Logs** (`⌥⌘L`).

## Install on macOS

Requires **macOS 13.0 or later** on **Apple silicon** (`arm64`).

1. Download `Neatelle-<version>-MacOS.pkg` from [GitHub Releases](../../releases).
2. Double-click the `.pkg` to install `Neatelle.app` into `/Applications`.

### First launch

If the release isn't signed with an Apple Developer ID yet, macOS may block it on first open:

1. Try opening **Neatelle** once and dismiss the warning.
2. Open **System Settings → Privacy & Security**.
3. Scroll to **Security**, click **Open Anyway** next to Neatelle, and confirm.

## Keyboard Shortcuts

### Formatting

| Shortcut | Action |
| --- | --- |
| `⌘ B` | Bold |
| `⌘ I` | Italic |
| `⌘ U` | Underline |
| `⇧ ⌘ X` | Strikethrough |
| `⌘ E` | Monostyled (inline code) |
| `⌘ K` | Add or edit link |
| `⌘ 1` | Title (Heading 1) |
| `⌘ 2` | Heading (Heading 2) |
| `⌘ 3` | Subheading (Heading 3) |
| `⌘ 0` | Body text |
| `⇧ ⌘ L` | Bulleted list |
| `⇧ ⌘ O` | Numbered list |
| `/code` | Insert code block |
| `⌘ Return` | Exit code block |

### Editor & App

| Shortcut | Action |
| --- | --- |
| `⌘ P` | Show or hide Notes sidebar |
| `⌘ +` / `⌘ -` | Make text bigger / smaller |
| `⌘ Z` / `⇧ ⌘ Z` | Undo / Redo |
| `⌘ ,` | Open Settings |
| `⌥ ⌘ L` | Open Diagnostic Logs |

## Architecture

- **`Sources/NeatelleCore` (C++):** Owns note storage, Markdown parsing and serialization, writing preferences, debounced autosave, diagnostics, and the GitHub release updater.
- **`Sources/NeatelleUI` (SwiftUI / AppKit):** Handles the macOS window chrome, sidebar, text view, code blocks, settings, and log inspector.
- **Data location:** Notes and preferences are stored locally in `~/Library/Application Support/Neatelle/`.

## Building from Source

Requires macOS with Swift 6 / Xcode toolchain.

```sh
# Build and open a local development app bundle
Scripts/package-app.sh

# Build a release app bundle at dist/Neatelle.app
Scripts/package-app.sh release

# Run the portable C++ core tests
swift run NeatelleCoreCppTests
```

## Feedback & Bugs

- Report issues on [GitHub Issues](../../issues)
- Share ideas on [GitHub Discussions](../../discussions)
