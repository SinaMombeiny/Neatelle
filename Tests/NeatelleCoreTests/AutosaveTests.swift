import CoreFoundation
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
        let firstID = String(cString: try XCTUnwrap(NeatelleCore.activeNoteId()))
        NeatelleCore.setBody("First note body")
        NeatelleCore.save()

        let secondID = String(cString: try XCTUnwrap(NeatelleCore.createNote()))
        XCTAssertNotEqual(firstID, secondID)
        NeatelleCore.setBody("Second note body")
        NeatelleCore.save()

        XCTAssertTrue(NeatelleCore.selectNote(firstID))
        XCTAssertEqual(NeatelleCore.body().map(String.init(cString:)), "First note body")
        XCTAssertTrue(NeatelleCore.selectNote(secondID))
        XCTAssertEqual(NeatelleCore.body().map(String.init(cString:)), "Second note body")

        let json = String(cString: try XCTUnwrap(NeatelleCore.notesJSON()))
        let data = try XCTUnwrap(json.data(using: .utf8))
        let notes = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let summaries = Dictionary(uniqueKeysWithValues: notes.compactMap { note -> (String, String)? in
            guard let id = note["id"] as? String, let preview = note["preview"] as? String else { return nil }
            return (id, preview)
        })
        XCTAssertEqual(summaries[firstID], "First note body")
        XCTAssertEqual(summaries[secondID], "Second note body")
    }

    func testMigrationDebounceFailureRecoveryAndPreferencesPersistence() throws {
        let originalHome = getenv("HOME").map { String(cString: $0) }
        let firstHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeatelleCompatibilityTests-\(UUID().uuidString)")
        let support = firstHome.appendingPathComponent("Library/Application Support")
        let currentDirectory = support.appendingPathComponent("Neatelle")
        let legacyDirectory = support.appendingPathComponent("SNote")
        let documentURL = currentDirectory.appendingPathComponent("Document.json")
        let temporaryURL = URL(fileURLWithPath: documentURL.path + ".tmp")
        let preferencesURL = currentDirectory.appendingPathComponent("Preferences.json")

        try FileManager.default.createDirectory(at: currentDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        let legacyJSON = #"{"title":"Imported SNote","body":"legacy text","modifiedAt":1}"#
        try Data(legacyJSON.utf8).write(to: legacyDirectory.appendingPathComponent("Document.json"))
        try Data("{invalid preferences".utf8).write(to: preferencesURL)
        XCTAssertEqual(setenv("HOME", firstHome.path, 1), 0)

        defer {
            NeatelleCore.shutdown()
            if let originalHome { _ = setenv("HOME", originalHome, 1) }
            try? FileManager.default.removeItem(at: firstHome)
        }

        NeatelleCore.initialize()
        XCTAssertEqual(NeatelleCore.title().map(String.init(cString:)), "Imported SNote")
        XCTAssertEqual(NeatelleCore.body().map(String.init(cString:)), "legacy text")
        XCTAssertTrue(try String(contentsOf: documentURL, encoding: .utf8).contains("Imported SNote"))
        XCTAssertEqual(NeatelleCore.fontFamily().map(String.init(cString:)), "Menlo")
        XCTAssertEqual(NeatelleCore.fontSize(), 15)
        XCTAssertEqual(NeatelleCore.lineSpacing(), 4)
        XCTAssertEqual(NeatelleCore.paragraphSpacing(), 8)
        XCTAssertEqual(NeatelleCore.editorMaxWidth(), 760)
        XCTAssertEqual(NeatelleCore.textAlignment().map(String.init(cString:)), "left")
        XCTAssertEqual(NeatelleCore.appearance().map(String.init(cString:)), "dark")

        // Rapid edits reset the 1.5 second timer instead of writing each keystroke.
        for index in 0..<10 { NeatelleCore.setBody("rapid edit \(index)") }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertFalse(try String(contentsOf: documentURL, encoding: .utf8).contains("rapid edit 9"))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(try String(contentsOf: documentURL, encoding: .utf8).contains("rapid edit 9"))

        // A failed temporary write must leave the old document intact.
        let stableJSON = try Data(contentsOf: documentURL)
        try FileManager.default.createDirectory(at: temporaryURL, withIntermediateDirectories: true)
        NeatelleCore.setBody("must not replace existing file yet")
        NeatelleCore.save()
        XCTAssertEqual(try Data(contentsOf: documentURL), stableJSON)
        try FileManager.default.removeItem(at: temporaryURL)
        NeatelleCore.save()
        XCTAssertTrue(try String(contentsOf: documentURL, encoding: .utf8)
            .contains("must not replace existing file yet"))

        let originalAttributes = try FileManager.default.attributesOfItem(atPath: documentURL.path)
        let originalFileNumber = originalAttributes[.systemFileNumber] as? NSNumber
        NeatelleCore.setBody("must not replace existing file yet")
        Thread.sleep(forTimeInterval: 1.8)
        let unchangedAttributes = try FileManager.default.attributesOfItem(atPath: documentURL.path)
        let unchangedFileNumber = unchangedAttributes[.systemFileNumber] as? NSNumber
        XCTAssertEqual(unchangedFileNumber, originalFileNumber)

        NeatelleCore.setFontFamily("Monaco")
        NeatelleCore.setFontSize(22)
        NeatelleCore.setLineSpacing(7)
        NeatelleCore.setParagraphSpacing(14)
        NeatelleCore.setEditorMaxWidth(1040)
        NeatelleCore.setTextAlignment("right")
        NeatelleCore.setAppearance("light")
        NeatelleCore.setBody("فارسی RTL — " + String(repeating: "large document ", count: 40_000))
        NeatelleCore.shutdown() // Immediate-close flush.
        let savedLargeDocument = try String(contentsOf: documentURL, encoding: .utf8)
        XCTAssertTrue(savedLargeDocument.contains("فارسی RTL"))
        XCTAssertGreaterThan(savedLargeDocument.count, 500_000)

        // Simulate a fresh launch and verify all preferences and the last document return.
        NeatelleCore.initialize()
        XCTAssertEqual(NeatelleCore.fontFamily().map(String.init(cString:)), "Monaco")
        XCTAssertEqual(NeatelleCore.fontSize(), 22)
        XCTAssertEqual(NeatelleCore.lineSpacing(), 7)
        XCTAssertEqual(NeatelleCore.paragraphSpacing(), 14)
        XCTAssertEqual(NeatelleCore.editorMaxWidth(), 1040)
        XCTAssertEqual(NeatelleCore.textAlignment().map(String.init(cString:)), "right")
        XCTAssertEqual(NeatelleCore.appearance().map(String.init(cString:)), "light")
        XCTAssertTrue(NeatelleCore.body().map(String.init(cString:))?.contains("فارسی RTL") == true)
        NeatelleCore.shutdown()

        // Fall back to the historical SNote.notes UserDefaults payload when no file exists.
        let secondHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeatelleLegacyDefaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: secondHome, withIntermediateDirectories: true)
        XCTAssertEqual(setenv("HOME", secondHome.path, 1), 0)
        let defaultsJSON = #"{"title":"Defaults import","body":"old defaults","modifiedAt":2}"#
        let defaultsData = defaultsJSON.data(using: .utf8)! as CFData
        CFPreferencesSetAppValue("SNote.notes" as CFString, defaultsData, kCFPreferencesCurrentApplication)
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        NeatelleCore.initialize()
        XCTAssertEqual(NeatelleCore.title().map(String.init(cString:)), "Defaults import")
        XCTAssertEqual(NeatelleCore.body().map(String.init(cString:)), "old defaults")
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            secondHome.appendingPathComponent("Library/Application Support/Neatelle/Document.json").path))
        NeatelleCore.shutdown()
        try? FileManager.default.removeItem(at: secondHome)
        CFPreferencesSetAppValue("SNote.notes" as CFString, nil, kCFPreferencesCurrentApplication)
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)

        let thirdHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeatellePreferenceDefaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: thirdHome, withIntermediateDirectories: true)
        XCTAssertEqual(setenv("HOME", thirdHome.path, 1), 0)
        NeatelleCore.initialize()
        XCTAssertEqual(NeatelleCore.fontFamily().map(String.init(cString:)), "Menlo")
        XCTAssertEqual(NeatelleCore.fontSize(), 15)
        XCTAssertEqual(NeatelleCore.lineSpacing(), 4)
        XCTAssertEqual(NeatelleCore.paragraphSpacing(), 8)
        XCTAssertEqual(NeatelleCore.editorMaxWidth(), 760)
        XCTAssertEqual(NeatelleCore.textAlignment().map(String.init(cString:)), "left")
        XCTAssertEqual(NeatelleCore.appearance().map(String.init(cString:)), "dark")
        NeatelleCore.shutdown()
        try? FileManager.default.removeItem(at: thirdHome)
    }
}
