import CxxStdlib
import Darwin
import Foundation
import NeatelleCore
import XCTest

final class AutosaveTests: XCTestCase {
    func testCreatingAndSelectingNotesKeepsEachDocumentIndependent() throws {
        let originalHome = getenv("HOME").map { String(cString: $0) }
        let isolatedHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeatelleNotesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
        XCTAssertEqual(setenv("HOME", isolatedHome.path, 1), 0)

        defer {
            NeatelleCore.shutdown()
            if let originalHome { _ = setenv("HOME", originalHome, 1) }
            try? FileManager.default.removeItem(at: isolatedHome)
        }

        NeatelleCore.initialize()
        let firstID = String(describing: NeatelleCore.activeNoteIdString())
        NeatelleCore.setBody(std.string("First note body"))
        NeatelleCore.save()

        let secondID = String(describing: NeatelleCore.createNoteString())
        XCTAssertNotEqual(firstID, secondID)
        NeatelleCore.setBody(std.string("Second note body"))
        NeatelleCore.save()

        XCTAssertTrue(NeatelleCore.selectNote(std.string(firstID)))
        XCTAssertEqual(String(describing: NeatelleCore.bodyString()), "First note body")
        XCTAssertTrue(NeatelleCore.selectNote(std.string(secondID)))
        XCTAssertEqual(String(describing: NeatelleCore.bodyString()), "Second note body")

        NeatelleCore.startLibraryLoad()
        NeatelleCore.waitForLibraryLoad()
        let notes = NeatelleCore.notesList()
        let summaries = Dictionary(uniqueKeysWithValues: notes.map { (String(describing: $0.id), String(describing: $0.preview)) })
        XCTAssertEqual(summaries[firstID], "First note body")
        XCTAssertEqual(summaries[secondID], "Second note body")

        // The sidebar's per-keystroke refresh only needs the active note.
        NeatelleCore.setBody(std.string("Second note body, edited"))
        let active = NeatelleCore.activeNoteSummary()
        XCTAssertEqual(String(describing: active.id), secondID)
        XCTAssertEqual(String(describing: active.preview), "Second note body, edited")
        XCTAssertTrue(active.active)
    }

    func testDebounceFailureRecoveryAndPreferencesPersistence() throws {
        let originalHome = getenv("HOME").map { String(cString: $0) }
        let firstHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeatelleCompatibilityTests-\(UUID().uuidString)")
        let support = firstHome.appendingPathComponent("Documents")
        let currentDirectory = support.appendingPathComponent("Neatelle Drafts")
        let preferencesURL = currentDirectory.appendingPathComponent("Preferences.json")

        try FileManager.default.createDirectory(at: currentDirectory, withIntermediateDirectories: true)
        try Data("{invalid preferences".utf8).write(to: preferencesURL)
        XCTAssertEqual(setenv("HOME", firstHome.path, 1), 0)

        defer {
            NeatelleCore.shutdown()
            if let originalHome { _ = setenv("HOME", originalHome, 1) }
            try? FileManager.default.removeItem(at: firstHome)
        }

        NeatelleCore.initialize()
        let activeID = String(describing: NeatelleCore.activeNoteIdString())
        let documentURL = currentDirectory
            .appendingPathComponent("Drafts")
            .appendingPathComponent("\(activeID).json")
        let temporaryURL = URL(fileURLWithPath: documentURL.path + ".tmp")
        XCTAssertEqual(String(describing: NeatelleCore.fontFamilyString()), "STIX Two Text")
        XCTAssertEqual(NeatelleCore.fontSize(), 24)
        XCTAssertEqual(NeatelleCore.lineSpacing(), 6)
        XCTAssertEqual(NeatelleCore.paragraphSpacing(), 1)
        XCTAssertEqual(NeatelleCore.editorMaxWidth(), 820)
        XCTAssertEqual(String(describing: NeatelleCore.textAlignmentString()), "left")
        XCTAssertEqual(String(describing: NeatelleCore.appearanceString()), "system")

        // Rapid edits reset the 800 ms timer instead of writing each keystroke.
        for index in 0..<10 { NeatelleCore.setBody(std.string("rapid edit \(index)")) }
        Thread.sleep(forTimeInterval: 0.4)
        if let early = try? String(contentsOf: documentURL, encoding: .utf8) {
            XCTAssertFalse(early.contains("rapid edit 9"))
        }
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(try String(contentsOf: documentURL, encoding: .utf8).contains("rapid edit 9"))

        // A failed temporary write must leave the old document intact.
        let stableJSON = try Data(contentsOf: documentURL)
        try FileManager.default.createDirectory(at: temporaryURL, withIntermediateDirectories: true)
        NeatelleCore.setBody(std.string("must not replace existing file yet"))
        NeatelleCore.save()
        XCTAssertEqual(try Data(contentsOf: documentURL), stableJSON)
        try FileManager.default.removeItem(at: temporaryURL)
        NeatelleCore.save()
        XCTAssertTrue(try String(contentsOf: documentURL, encoding: .utf8)
            .contains("must not replace existing file yet"))

        let originalAttributes = try FileManager.default.attributesOfItem(atPath: documentURL.path)
        let originalFileNumber = originalAttributes[.systemFileNumber] as? NSNumber
        NeatelleCore.setBody(std.string("must not replace existing file yet"))
        Thread.sleep(forTimeInterval: 1.0)
        let unchangedAttributes = try FileManager.default.attributesOfItem(atPath: documentURL.path)
        let unchangedFileNumber = unchangedAttributes[.systemFileNumber] as? NSNumber
        XCTAssertEqual(unchangedFileNumber, originalFileNumber)

        NeatelleCore.setFontFamily(std.string("Monaco"))
        NeatelleCore.setFontSize(22)
        NeatelleCore.setLineSpacing(7)
        NeatelleCore.setParagraphSpacing(14)
        NeatelleCore.setEditorMaxWidth(1040)
        NeatelleCore.setTextAlignment(std.string("right"))
        NeatelleCore.setAppearance(std.string("light"))
        NeatelleCore.setBody(std.string("فارسی RTL — " + String(repeating: "large document ", count: 40_000)))
        NeatelleCore.shutdown() // Immediate-close flush.
        let savedLargeDocument = try String(contentsOf: documentURL, encoding: .utf8)
        XCTAssertTrue(savedLargeDocument.contains("فارسی RTL"))
        XCTAssertGreaterThan(savedLargeDocument.count, 500_000)

        // Simulate a fresh launch and verify all preferences and the last document return.
        NeatelleCore.initialize()
        XCTAssertEqual(String(describing: NeatelleCore.fontFamilyString()), "Monaco")
        XCTAssertEqual(NeatelleCore.fontSize(), 22)
        XCTAssertEqual(NeatelleCore.lineSpacing(), 7)
        XCTAssertEqual(NeatelleCore.paragraphSpacing(), 14)
        XCTAssertEqual(NeatelleCore.editorMaxWidth(), 1040)
        XCTAssertEqual(String(describing: NeatelleCore.textAlignmentString()), "right")
        XCTAssertEqual(String(describing: NeatelleCore.appearanceString()), "light")
        XCTAssertTrue(String(describing: NeatelleCore.bodyString()).contains("فارسی RTL"))
        NeatelleCore.shutdown()
    }
}
