import XCTest
@testable import CopyPasta

/// The installed app keeps its folder; everything built from a branch stays out of it.
final class AppIdentityTests: XCTestCase {
    private let real = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CopyPasta", isDirectory: true).path

    func testTheInstalledAppAlwaysOpensTheRealFolder() throws {
        for environment in [[:], ["COPYPASTA_DATA_DIR": "/tmp/elsewhere"]] {
            XCTAssertEqual(AppIdentity.dataFolder(for: AppIdentity.installed, environment: environment).path, real)
        }
        // Releases are built with this Info.plist: another identifier there would show everybody
        // an empty history.
        let plist = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../Info.plist").standardized
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, AppIdentity.installed)
    }

    func testEverythingElseGetsItsOwnFolder() {
        for id in [AppIdentity.dev, "com.apple.dt.xctest.tool", ""] {
            XCTAssertEqual(AppIdentity.dataFolder(for: id, environment: ["COPYPASTA_DATA_DIR": "/tmp/elsewhere"]).path,
                           "/tmp/elsewhere")
            for environment in [[:], ["COPYPASTA_DATA_DIR": ""]] {
                let folder = AppIdentity.dataFolder(for: id, environment: environment).path
                XCTAssertTrue(folder.hasPrefix(FileManager.default.temporaryDirectory.path), folder)
                XCTAssertNotEqual(folder, AppIdentity.dataFolder(for: id, environment: environment).path, "shared with another run")
            }
        }
    }

    /// These tests included: what they save and log never lands in the history of whoever runs them.
    @MainActor
    func testTheseTestsWriteToTheirOwnFolder() throws {
        let paths = [AppIdentity.dataFolder, DB.supportDir, DB.imagesDir, DictationStorage.root,
                     SuperSamuelImport.supportDirectory, PasteImport.store].map(\.path)
        for path in paths {
            XCTAssertFalse(path.hasPrefix((real as NSString).deletingLastPathComponent), path)
        }

        let message = "test \(UUID().uuidString)"
        plog(message)
        DB.shared.upsert(Capture(kind: .text, plainText: message, contentHash: message))
        let log = try String(contentsOf: AppIdentity.dataFolder.appendingPathComponent("copypasta.log"), encoding: .utf8)
        XCTAssertTrue(log.contains(message))
        XCTAssertTrue(FileManager.default.fileExists(atPath: AppIdentity.dataFolder.appendingPathComponent("copypasta.db").path))
        XCTAssertEqual(DB.shared.recent(matching: message).map(\.plainText), [message])
    }
}
