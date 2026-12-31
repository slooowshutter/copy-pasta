import AppKit
import XCTest
@testable import CopyPasta

@MainActor
final class PasteShortcutTests: XCTestCase {
    private let richText = Data(#"{\rtf1\b Hello}"#.utf8)
    private let html = Data("<b>Hello</b>".utf8)

    private func copySample(to board: NSPasteboard) {
        board.clearContents()
        board.setString("Hello", forType: .string)
        board.setData(richText, forType: .rtf)
        board.setData(html, forType: .html)
    }

    private func pressV(_ flags: CGEventFlags) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: Paster.keyCodeForV(), keyDown: true))
        event.flags = flags
        return event
    }

    func testCommandVPresentsOnlyPlainTextThenRestoresTheWholeClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let watcher = ClipboardWatcher(pasteboard: board)
        let shortcuts = PasteShortcuts(watcher: watcher)
        defer { shortcuts.setEnabled(false) }
        copySample(to: board)
        let custom = NSPasteboard.PasteboardType("com.example.editor")
        board.setString("extra", forType: custom)
        watcher.skipCurrentChange()

        shortcuts.handle(try pressV(.maskCommand))
        XCTAssertEqual(board.string(forType: .string), "Hello")
        XCTAssertNil(board.data(forType: .html))
        XCTAssertNil(board.data(forType: .rtf))
        XCTAssertNil(board.data(forType: custom))

        for _ in 0..<100 {
            if board.data(forType: .rtf) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(board.data(forType: .rtf), richText)
        XCTAssertEqual(board.data(forType: .html), html)
        XCTAssertEqual(board.string(forType: custom), "extra")
        XCTAssertTrue(watcher.hasSeenCurrentChange)
    }

    func testOptionCommandVPastesTheOriginalEvenRightAfterRepeatedPlainPastes() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shortcuts = PasteShortcuts(watcher: ClipboardWatcher(pasteboard: board))
        copySample(to: board)

        shortcuts.handle(try pressV(.maskCommand))
        shortcuts.handle(try pressV(.maskCommand))
        XCTAssertNil(board.data(forType: .rtf))

        let styled = try pressV([.maskCommand, .maskAlternate])
        shortcuts.handle(styled)
        XCTAssertEqual(styled.flags, .maskCommand)
        XCTAssertEqual(board.data(forType: .rtf), richText)
        XCTAssertEqual(board.data(forType: .html), html)
    }

    func testRichTextEditorGetsBoldOnlyWithOption() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shortcuts = PasteShortcuts(watcher: ClipboardWatcher(pasteboard: board))
        copySample(to: board)
        func pastesBold(_ flags: CGEventFlags) throws -> Bool {
            let editor = NSTextView(frame: .zero)
            editor.isRichText = true
            editor.font = .systemFont(ofSize: 13)
            shortcuts.handle(try pressV(flags))
            guard editor.readSelection(from: board), editor.string == "Hello" else {
                XCTFail("The editor should receive the sample text")
                return false
            }
            let font = try XCTUnwrap(editor.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            return NSFontManager.shared.traits(of: font).contains(.boldFontMask)
        }

        XCTAssertTrue(try pastesBold([.maskCommand, .maskAlternate]))
        XCTAssertFalse(try pastesBold(.maskCommand))
        shortcuts.restore()
    }

    func testRestorationNeverReplacesANewerCopy() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shortcuts = PasteShortcuts(watcher: ClipboardWatcher(pasteboard: board))
        copySample(to: board)
        shortcuts.handle(try pressV(.maskCommand))
        board.clearContents()
        board.setString("New copy", forType: .string)
        shortcuts.restore()
        XCTAssertEqual(board.string(forType: .string), "New copy")
        XCTAssertNil(board.data(forType: .rtf))
    }

    func testNativeShortcutsAndCopyPastasOwnPastePassThrough() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let watcher = ClipboardWatcher(pasteboard: board)
        let shortcuts = PasteShortcuts(watcher: watcher)
        copySample(to: board)
        let count = board.changeCount

        shortcuts.handle(try pressV([.maskCommand, .maskShift]))
        shortcuts.handle(try pressV([.maskCommand, .maskControl]))
        let fromPanel = try pressV(.maskCommand)
        fromPanel.setIntegerValueField(.eventSourceUserData, value: Paster.eventTag)
        shortcuts.handle(fromPanel)
        watcher.isPaused = true
        shortcuts.handle(try pressV(.maskCommand))
        XCTAssertEqual(board.changeCount, count)
    }

    func testFileMovesImageCopiesAndPrivateItemsAreUntouched() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shortcuts = PasteShortcuts(watcher: ClipboardWatcher(pasteboard: board))
        let protected: [NSPasteboard.PasteboardType] = [
            .fileURL, .png, .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType")
        ]
        for type in protected {
            board.clearContents()
            board.setString("https://example.com/image", forType: .string)
            board.setData(html, forType: .html)
            board.setData(Data("file:///sample.png".utf8), forType: type)
            let count = board.changeCount
            let optionV = try pressV([.maskAlternate, .maskCommand])
            shortcuts.handle(optionV)
            shortcuts.handle(try pressV(.maskCommand))
            XCTAssertEqual(optionV.flags, [.maskAlternate, .maskCommand], type.rawValue)
            XCTAssertEqual(board.changeCount, count, type.rawValue)
        }
    }
}
