import XCTest
import Network
import Sparkle
@testable import CopyPasta

final class UpdateDriverTests: XCTestCase {
    @MainActor
    func testSkippingAReleaseOnlySuppressesThatBuild() async throws {
        // Use a separate bundle so Sparkle never reads or changes the user's skip history.
        let id = "test.CopyPasta.Updater.\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).app")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw URLError(.timedOut)
        }

        let feed = root.appendingPathComponent("appcast.xml")
        // Sparkle requires HTTP even for a local fixture.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let body = (try? Data(contentsOf: feed)) ?? Data()
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        try await waitUntil { (listener.port?.rawValue ?? 0) > 0 }
        let port = try XCTUnwrap(listener.port)
        let info: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundleName": "Test", "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0", "SUFeedURL": "http://127.0.0.1:\(port)/appcast.xml",
            "SUPublicEDKey": Data(repeating: 1, count: 32).base64EncodedString(),
            "SUEnableAutomaticChecks": false, "SUAllowsAutomaticUpdates": false
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: root.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: root))
        UserDefaults(suiteName: id)?.set(true, forKey: "SUAutomaticallyUpdate")
        let driver = UpdateDriver(hostBundle: bundle, delegate: nil)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: nil)
        try updater.start()
        XCTAssertFalse(updater.automaticallyDownloadsUpdates)

        func check(_ build: Int) async throws {
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
            <channel><title>Test</title><item>
            <sparkle:version>\(build)</sparkle:version>
            <sparkle:shortVersionString>1.\(build)</sparkle:shortVersionString>
            <enclosure url="https://example.invalid/app.zip" length="123" type="application/octet-stream"/>
            </item></channel></rss>
            """
            try xml.write(to: feed, atomically: true, encoding: .utf8)
            updater.checkForUpdatesInBackground()
            try await waitUntil { driver.pendingVersion != nil || !updater.sessionInProgress }
        }

        for build in [2, 3] {
            try await check(build)
            XCTAssertEqual(driver.pendingVersion, "1.\(build)")
            XCTAssertFalse(driver.offerPendingUpdate { item in
                XCTAssertEqual(item.displayVersionString, "1.\(build)")
                return false
            })
            XCTAssertFalse(driver.offerPendingUpdate { _ in XCTFail("Duplicate prompt"); return true })
            try await waitUntil { !updater.sessionInProgress }
            try await check(build)
            XCTAssertNil(driver.pendingVersion)
        }
    }
}
