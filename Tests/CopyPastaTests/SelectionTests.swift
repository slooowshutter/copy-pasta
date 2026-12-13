import XCTest
@testable import CopyPasta

final class SelectionTests: XCTestCase {
    func testCommandClickAddsAndRemovesOneCardButNeverTheLast() {
        let state = DrawerState()
        state.items = (0..<6).map {
            ClipItem(id: $0, createdAt: Date(), kind: .text, plainText: "\($0)", rtf: nil, html: nil,
                     imagePath: nil, thumb: nil, filePaths: [], sourceBundleID: nil, sourceAppName: nil,
                     contentHash: "\($0)", charCount: 1, pixelW: 0, pixelH: 0)
        }
        state.selectSingle(0)
        state.toggle(3)
        state.toggle(5)
        XCTAssertEqual(state.selectedIndices, [0, 3, 5])
        state.toggle(3)
        XCTAssertEqual(state.selectedIndices, [0, 5])
        state.toggle(0)
        state.toggle(5)   // the last one stays
        XCTAssertEqual(state.selectedIndices, [5])
    }

    /// ⌘T names the whole selection, typed on the cursor's card; right-clicking a card
    /// outside the selection names just that one. (Only cancels: saving writes the real DB.)
    func testTitlingTakesTheSelectionAndItsSharedTitle() {
        let ctrl = PanelController(watcher: ClipboardWatcher())
        let state = ctrl.state
        state.items = (0..<4).map {
            ClipItem(id: $0, createdAt: Date(), kind: .text, plainText: "\($0)", rtf: nil, html: nil,
                     imagePath: nil, thumb: nil, filePaths: [], sourceBundleID: nil, sourceAppName: nil,
                     contentHash: "\($0)", charCount: 1, pixelW: 0, pixelH: 0, title: $0 == 3 ? "Other" : "SMS")
        }
        state.selectSingle(0)
        state.toggle(2)
        ctrl.beginTitling()
        XCTAssertEqual(state.titlingIDs, [0, 2])
        XCTAssertEqual(state.titleFieldID, 2)
        XCTAssertEqual(state.titleDraft, "SMS")   // the title they share
        ctrl.finishTitling(save: false)
        XCTAssertNil(state.titleFieldID)

        state.toggle(3)
        ctrl.beginTitling()
        XCTAssertEqual(state.titleDraft, "")      // different titles: start blank
        ctrl.finishTitling(save: false)

        ctrl.beginTitling(at: 1)                  // right-click › Rename outside the selection
        XCTAssertEqual(state.selectedIndices, [1])
        XCTAssertEqual(state.titlingIDs, [1])
        ctrl.finishTitling(save: false)
    }
}
