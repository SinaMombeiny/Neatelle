# Neatelle
<img width="971" height="639" alt="713777249-4d0833d8-4703-490b-a8b0-d93ae0afca11" src="https://github.com/user-attachments/assets/55e571f7-b6c3-479e-b419-cb919cf18571" />


A native macOS notes app built with SwiftUI and a C++23 application core.

## Architecture

- Swift and SwiftUI contain presentation code only: views, layout, typography,
  window styling, and forwarding text changes.
- `NeatelleCore` owns document state, text processing, JSON serialization,
  legacy preference migration, debounced automatic saving, writing preferences,
  and file persistence.
- Notes are saved to `~/Library/Application Support/Neatelle/Document.json`.
  On first launch, documents from the previous `SNote` data folder or the
  `SNote.notes` UserDefaults entry are migrated. Writing preferences are saved
  separately in the same application support folder.

## Run as a standalone macOS app

Install Xcode 27 with Swift 6.4 on macOS. You do not need to open the Xcode app.

From the project root, run this in the integrated terminal:

```sh
Scripts/package-app.sh
```

The script builds the SwiftPM executable, wraps it as `dist/Neatelle.app`, signs
it with an ad-hoc local signature, and opens it through macOS Launch Services.
The app runs independently from the terminal. You can also open
`dist/Neatelle.app` directly from Finder.

To create and open a release build from the integrated terminal:

```sh
Scripts/package-app.sh release
```

The generated app is at `dist/Neatelle.app`. You can open it from Finder or drag
it to Applications. The Neatelle glass logo is included as the macOS app icon. Local ad-hoc signing is for development; distributing the app to other
people requires the Developer ID signing and notarization process described
below.

## Automatic macOS builds

Every push to `main` also builds Neatelle as a macOS ZIP archive. The build does
not create a GitHub Release or require a version tag.

To download the latest build, open the repository's **Actions** tab, select the
latest successful **Build macOS app** run, and download the
`Neatelle-macOS-app` artifact. Extract the downloaded artifact, then extract
`Neatelle-macOS.zip` and move `Neatelle.app` to Applications. Artifacts are kept
for 14 days. This is a build for manual installation; it does not replace the
app already installed on your Mac.

## Updating Neatelle

Choose **Neatelle → Check for Updates...** from the macOS menu to check GitHub Releases.
The updater downloads the app archive and verifies its Ed25519 signature before
installing it. It is implemented with the macOS SDK and does not bundle Sparkle.

To publish signed update archives, add a GitHub Actions repository secret named
`NEATELLE_UPDATE_PRIVATE_KEY` (or the existing `SNOTE_UPDATE_PRIVATE_KEY`)
containing the PEM private key matching the public
key embedded in `Sources/NeatelleCore/NeatelleUpdater.cpp`. Keep that private key
out of the repository. If the secret is missing, the release workflow publishes
the installer but skips the auto-update archive and signature.

The updater can replace Neatelle without administrator access only when its
current app folder is writable. For this, install the app at
`~/Applications/Neatelle.app`; an app installed in `/Applications` may require
administrator authorization. The app preserves its existing bundle identifier
(`com.sinamombeiny.snote`). Releases publish Neatelle and legacy SNote archive
names with the same signature so already-installed versions continue to update.

## macOS download

Download `Neatelle-macOS.pkg` or `Neatelle-macOS.zip` from
[GitHub Releases](https://github.com/SinaMombeiny/Neatelle/releases).

Open the DMG and drag `Neatelle.app` to the Applications folder.
If macOS says Apple could not verify the app, remove the downloaded app
quarantine flag, then open it:

```sh
xattr -cr /Applications/Neatelle.app
open /Applications/Neatelle.app
```

For a warning-free download, this repository supports Apple Developer
ID signing and notarization. Configure these GitHub Actions secrets:
`BUILD_CERTIFICATE_BASE64`, `P12_PASSWORD`, `KEYCHAIN_PASSWORD`,
`NOTARIZATION_APPLE_ID`, `NOTARIZATION_PASSWORD`, and
`NOTARIZATION_TEAM_ID`.
