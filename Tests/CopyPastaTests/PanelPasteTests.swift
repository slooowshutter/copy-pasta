import AppKit
import XCTest
@testable import CopyPasta

@MainActor
final class PanelPasteTests: XCTestCase {
    private func makePanel(for capture: Capture, on board: NSPasteboard) -> PanelController {
        let watcher = ClipboardWatcher(pasteboard: board)
        watcher.isPaused = true
        let panel = PanelController(watcher: watcher)
        let db = DB(path: ":memory:")
        db.upsert(capture)
        panel.state.items = db.recent()
        return panel
    }

    func testReturnPastesPlainTextAndOptionReturnStillHasTheOriginalFormatting() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rtf = Data(#"{\rtf1\b One\par Two}"#.utf8)
        let html = Data("<b>One<br>Two</b>".utf8)
        let card = Capture(kind: .text, plainText: "One\nTwo", rtf: rtf, html: html, contentHash: "sample")
        let panel = makePanel(for: card, on: board)

        panel.commitSelection()

        XCTAssertEqual(board.string(forType: .string), "One\nTwo")
        XCTAssertNil(board.data(forType: .rtf))
        XCTAssertNil(board.data(forType: .html))

        panel.commitSelection(modifiers: .option)

        XCTAssertEqual(board.string(forType: .string), "One\nTwo")
        XCTAssertEqual(board.data(forType: .rtf), rtf)
        XCTAssertEqual(board.data(forType: .html), html)
    }

    func testCopyAndPasteBothDefaultToThePlainURL() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let html = Data(#"<a href="https://example.com">Example</a>"#.utf8)
        let link = Capture(kind: .link, plainText: "https://example.com", html: html, contentHash: "link")
        let panel = makePanel(for: link, on: board)

        panel.commitSelection(modifiers: .option)
        XCTAssertEqual(board.data(forType: .html), html)

        panel.copy(panel.state.selectedItems)
        XCTAssertEqual(board.string(forType: .string), "https://example.com")
        XCTAssertNil(board.data(forType: .html))

        panel.paste(panel.state.selectedItems)
        XCTAssertEqual(board.string(forType: .string), "https://example.com")
        XCTAssertNil(board.data(forType: .html))
    }
}
