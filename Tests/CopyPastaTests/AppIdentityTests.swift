import XCTest
@testable import CopyPasta

/// The installed app keeps its folder; everything built from a branch stays out of it.
final class AppIdentityTests: XCTestCase {
    private let real = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CopyPasta", isDirectory: true).path

    func testTheInstalledAppAlwaysOpensTheRealFolder() throws {
        for environment in [[:], ["COPYPASTA_DATA_DIR": "/tmp/elsewhere"]] {
            XCTAssertEqual(AppIdentity.dataFolder(for: AppIdentity.installed, environment: environment)?.path, real)
        }
        // Releases are built with this Info.plist: another identifier there would show everybody
        // an empty history.
        let plist = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../Info.plist").standardized
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, AppIdentity.installed)
    }

    func testEverythingElseGetsItsOwnFolder() throws {
        for id in [AppIdentity.dev, "com.apple.dt.xctest.tool", ""] {
            XCTAssertEqual(AppIdentity.dataFolder(for: id, environment: ["COPYPASTA_DATA_DIR": "/tmp/elsewhere"])?.path,
                           "/tmp/elsewhere")
            for environment in [[:], ["COPYPASTA_DATA_DIR": ""]] {
                let folder = try XCTUnwrap(AppIdentity.dataFolder(for: id, environment: environment)).path
                XCTAssertTrue(folder.hasPrefix(FileManager.default.temporaryDirectory.path), folder)
                XCTAssertNotEqual(folder, AppIdentity.dataFolder(for: id, environment: environment)?.path, "shared with another run")
            }
        }
    }

    /// On a made-up folder, so that this never goes near the real one.
    func testADevBuildSentToTheInstalledAppsFolderIsRefused() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let theirs = temp.appendingPathComponent("CopyPasta", isDirectory: true)
        let link = temp.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: theirs.appendingPathComponent("images"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: theirs)
        defer { try? FileManager.default.removeItem(at: temp) }

        func folder(_ path: String) -> URL? {
            AppIdentity.dataFolder(for: AppIdentity.dev, environment: ["COPYPASTA_DATA_DIR": path], installedFolder: theirs)
        }
        for path in [theirs.path, theirs.path + "/", theirs.path + "/images", temp.path + "/copypasta", link.path, link.path + "/images"] {
            XCTAssertNil(folder(path), path)
        }
        XCTAssertEqual(folder(theirs.path + " Dev")?.path, theirs.path + " Dev")
        XCTAssertEqual(AppIdentity.installedFolder.path, real)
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
