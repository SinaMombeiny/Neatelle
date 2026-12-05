import AppKit
import CryptoKit
import Darwin
import Foundation

@MainActor
final class SNoteUpdater: NSObject {
    static let shared = SNoteUpdater()

    private let publicKey = Data(base64Encoded: "6V1bMwRYCZynKPPksgPvF7xuejCxC9bSTqiZR4RVzYY=")!
    private let bundleIdentifier = "com.sinamombeiny.snote"
    private let repository = "SinaMombeiny/SNote"
    private var isChecking = false

    func checkForUpdates() {
        guard !isChecking else { return }
        isChecking = true
        Task {
            defer { isChecking = false }
            do {
                try await downloadAndInstallIfNeeded()
            } catch {
                showMessage("Update SNote", message: error.localizedDescription)
            }
        }
    }

    private func downloadAndInstallIfNeeded() async throws {
        let apiURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("SNote macOS updater", forHTTPHeaderField: "User-Agent")

        let (releaseData, response) = try await URLSession.shared.data(for: request)
        try requireHTTP200(response)
        let release = try JSONDecoder().decode(GitHubRelease.self, from: releaseData)

        guard let installedVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
            throw UpdateError.missingInstalledVersion
        }
        guard isNewer(release.tagName, than: installedVersion) else {
            showMessage("Update SNote", message: "SNote is already up to date.")
            return
        }

        guard let archiveAsset = release.assets.first(where: { $0.name == "SNote-macOS.zip" }),
              let signatureAsset = release.assets.first(where: { $0.name == "SNote-macOS.zip.sig" }),
              let archiveURL = URL(string: archiveAsset.browserDownloadURL),
              let signatureURL = URL(string: signatureAsset.browserDownloadURL) else {
            throw UpdateError.missingReleaseAssets
        }

        let (signatureData, signatureResponse) = try await URLSession.shared.data(from: signatureURL)
        try requireHTTP200(signatureResponse)
        guard let signatureText = String(data: signatureData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let signature = Data(base64Encoded: signatureText) else {
            throw UpdateError.invalidSignature
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("SNote-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let archiveOnDisk = staging.appendingPathComponent("SNote-macOS.zip")
        let (temporaryArchive, archiveResponse) = try await URLSession.shared.download(from: archiveURL)
        try requireHTTP200(archiveResponse)
        try FileManager.default.moveItem(at: temporaryArchive, to: archiveOnDisk)

        let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        let archive = try Data(contentsOf: archiveOnDisk, options: .mappedIfSafe)
        guard key.isValidSignature(signature, for: archive) else {
            try? FileManager.default.removeItem(at: staging)
            throw UpdateError.signatureCheckFailed
        }

        let signatureFile = staging.appendingPathComponent("SNote-macOS.zip.sig")
        try signature.write(to: signatureFile, options: .atomic)

        let extractedApp = staging.appendingPathComponent("SNote.app", isDirectory: true)
        try Self.runInstallerCommand("/usr/bin/ditto", arguments: ["-x", "-k", archiveOnDisk.path, staging.path])

        guard let downloadedBundle = Bundle(url: extractedApp),
              downloadedBundle.bundleIdentifier == bundleIdentifier,
              let downloadedVersion = downloadedBundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              isNewer(downloadedVersion, than: installedVersion),
              normalizedVersion(release.tagName) == normalizedVersion(downloadedVersion) else {
            try? FileManager.default.removeItem(at: staging)
            throw UpdateError.invalidApplication
        }

        // Only clear download quarantine after the signed archive has been verified.
        try? Self.runInstallerCommand("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", extractedApp.path])

        let destination = Bundle.main.bundleURL.standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            try? FileManager.default.removeItem(at: staging)
            throw UpdateError.installLocationNotWritable
        }

        guard let executable = Bundle.main.executableURL else {
            try? FileManager.default.removeItem(at: staging)
            throw UpdateError.missingExecutable
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--snote-install-update",
            archiveOnDisk.path,
            signatureFile.path,
            destination.path,
            String(ProcessInfo.processInfo.processIdentifier)
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        NSApp.terminate(nil)
    }

    static func runInstallerIfNeeded() -> Bool {
        let arguments = CommandLine.arguments
        guard arguments.count == 6, arguments[1] == "--snote-install-update" else {
            return false
        }

        let archiveURL = URL(fileURLWithPath: arguments[2])
        let signatureURL = URL(fileURLWithPath: arguments[3])
        let destination = URL(fileURLWithPath: arguments[4])
        guard let oldPID = Int32(arguments[5]) else { exit(EXIT_FAILURE) }

        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let verifiedStage = fileManager.temporaryDirectory
            .appendingPathComponent("SNote-verified-\(UUID().uuidString)", isDirectory: true)
        let replacement = parent.appendingPathComponent(".SNote-update-\(UUID().uuidString).app", isDirectory: true)
        let backup = parent.appendingPathComponent(".SNote-previous-\(UUID().uuidString).app", isDirectory: true)

        do {
            let signatureContents = try String(contentsOf: signatureURL, encoding: .utf8)
            guard let signatureText = signatureContents
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nonEmpty,
                  let signature = Data(base64Encoded: signatureText) else {
                throw UpdateError.invalidSignature
            }

            let publicKeyData = Data(base64Encoded: "6V1bMwRYCZynKPPksgPvF7xuejCxC9bSTqiZR4RVzYY=")!
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
            let archiveData = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
            guard publicKey.isValidSignature(signature, for: archiveData) else {
                throw UpdateError.signatureCheckFailed
            }

            try fileManager.createDirectory(at: verifiedStage, withIntermediateDirectories: true)
            try runInstallerCommand("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, verifiedStage.path])
            let verifiedApp = verifiedStage.appendingPathComponent("SNote.app", isDirectory: true)

            guard let newBundle = Bundle(url: verifiedApp),
                  newBundle.bundleIdentifier == "com.sinamombeiny.snote",
                  let newVersion = newBundle.infoDictionary?["CFBundleShortVersionString"] as? String,
                  let oldBundle = Bundle(url: destination),
                  oldBundle.bundleIdentifier == "com.sinamombeiny.snote",
                  let oldVersion = oldBundle.infoDictionary?["CFBundleShortVersionString"] as? String,
                  isVersionNewer(newVersion, than: oldVersion),
                  fileManager.isWritableFile(atPath: parent.path) else {
                throw UpdateError.invalidApplication
            }

            try? runInstallerCommand("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", verifiedApp.path])

            while kill(oldPID, 0) == 0 || errno == EPERM {
                usleep(100_000)
            }

            try runInstallerCommand("/usr/bin/ditto", arguments: [verifiedApp.path, replacement.path])
            try fileManager.moveItem(at: destination, to: backup)
            do {
                try fileManager.moveItem(at: replacement, to: destination)
            } catch {
                try? fileManager.moveItem(at: backup, to: destination)
                throw error
            }

            try? fileManager.removeItem(at: backup)
            try? fileManager.removeItem(at: verifiedStage)
            try? fileManager.removeItem(at: archiveURL.deletingLastPathComponent())
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [destination.path]
            try open.run()
            exit(EXIT_SUCCESS)
        } catch {
            try? fileManager.removeItem(at: replacement)
            try? fileManager.removeItem(at: verifiedStage)
            if !fileManager.fileExists(atPath: destination.path),
               fileManager.fileExists(atPath: backup.path) {
                try? fileManager.moveItem(at: backup, to: destination)
            }
            exit(EXIT_FAILURE)
        }
    }

    private static func isVersionNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ value: String) -> [Int] {
            let normalized = value.hasPrefix("v") ? String(value.dropFirst()) : value
            return normalized.split(separator: ".").map { Int($0) ?? 0 }
        }

        let candidateParts = parts(candidate)
        let currentParts = parts(current)
        for index in 0..<max(candidateParts.count, currentParts.count) {
            let lhs = index < candidateParts.count ? candidateParts[index] : 0
            let rhs = index < currentParts.count ? currentParts[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    private static func runInstallerCommand(_ executable: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.archiveExtractionFailed
        }
    }

    private func requireHTTP200(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw UpdateError.downloadFailed
        }
    }

    private func isNewer(_ candidate: String, than current: String) -> Bool {
        let candidateParts = versionParts(candidate)
        let currentParts = versionParts(current)
        for index in 0..<max(candidateParts.count, currentParts.count) {
            let lhs = index < candidateParts.count ? candidateParts[index] : 0
            let rhs = index < currentParts.count ? currentParts[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    private func normalizedVersion(_ value: String) -> String {
        value.hasPrefix("v") ? String(value.dropFirst()) : value
    }

    private func versionParts(_ value: String) -> [Int] {
        normalizedVersion(value)
            .split(separator: ".")
            .map { Int($0) ?? 0 }
    }

    private func showMessage(_ title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private enum UpdateError: LocalizedError {
        case missingInstalledVersion
        case missingReleaseAssets
        case invalidSignature
        case signatureCheckFailed
        case invalidApplication
        case installLocationNotWritable
        case missingExecutable
        case downloadFailed
        case archiveExtractionFailed

        var errorDescription: String? {
            switch self {
            case .missingInstalledVersion:
                return "SNote could not read its installed version."
            case .missingReleaseAssets:
                return "This GitHub release does not contain the signed SNote update files yet."
            case .invalidSignature:
                return "The update signature file is invalid."
            case .signatureCheckFailed:
                return "The update signature did not match. SNote did not install this file."
            case .invalidApplication:
                return "The downloaded file is not the matching newer SNote application."
            case .installLocationNotWritable:
                return "SNote cannot replace itself in this location. Move SNote to your user Applications folder (~/Applications), reopen it there, then try again."
            case .missingExecutable:
                return "SNote could not locate its app executable."
            case .downloadFailed:
                return "SNote could not download the latest release from GitHub."
            case .archiveExtractionFailed:
                return "SNote could not unpack the update."
            }
        }
    }
}

@MainActor
final class SNoteAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        installUpdateMenuItem()
    }

    private func installUpdateMenuItem() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu,
              !appMenu.items.contains(where: { $0.identifier?.rawValue == "SNote.Update" }),
              let servicesIndex = appMenu.items.firstIndex(where: { $0.title == "Services" }) else {
            return
        }

        let item = NSMenuItem(title: "Update SNote", action: #selector(updateSNote), keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier("SNote.Update")
        item.target = self
        appMenu.insertItem(item, at: servicesIndex + 1)
    }

    @objc private func updateSNote() {
        SNoteUpdater.shared.checkForUpdates()
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private struct GitHubRelease: Decodable {
    let tagName: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: String

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }
}
