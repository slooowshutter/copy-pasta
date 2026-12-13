import XCTest
@testable import CopyPasta

final class PinboardReorderTests: XCTestCase {
    func testOnlyPinsFromTheOpenBoardCanBeReordered() {
        let db = DB(path: ":memory:")
        let board = db.createBoard(name: "Ideas", colorHex: "#FF8A3D")
        db.upsert(Capture(kind: .text, contentHash: "history"))
        db.upsert(Capture(kind: .text, contentHash: "pin"), boardID: board.id)
        let state = DrawerState()
        state.items = db.recent()
        XCTAssertFalse(state.canMovePins(state.items))
        state.currentBoardID = board.id
        let pins = db.recent(boardID: board.id)
        XCTAssertFalse(state.canMovePins(pins + state.items))
        XCTAssertFalse(db.savePinOrder(state.items.map(\.id), on: board.id))
        XCTAssertEqual(db.recent(), state.items)
        XCTAssertEqual(db.recent(boardID: board.id), pins)
    }

    func testDroppingSeparateSelectedCardsMovesAndSelectsThemAsAGroup() {
        let db = DB(path: ":memory:")
        let board = db.createBoard(name: "Ideas", colorHex: "#FF8A3D")
        for id in ["E", "D", "C", "B", "A"] {
            db.upsert(Capture(kind: .text, contentHash: id), boardID: board.id)
        }
        let state = DrawerState()
        state.currentBoardID = board.id
        state.items = db.recent(boardID: board.id)
        state.selectSingle(3)
        state.toggle(1)
        state.previewPinMove(state.selectedItems, before: 5)
        XCTAssertEqual(state.pinMove?.gap, 3..<5)
        XCTAssertTrue(state.commitPinMove(in: db))
        XCTAssertNil(state.pinMove)
        XCTAssertEqual(state.items.map(\.contentHash), ["A", "C", "E", "B", "D"])
        XCTAssertEqual(state.selectedItems.map(\.contentHash), ["B", "D"])
        XCTAssertEqual(state.items, db.recent(boardID: board.id))
    }

    func testNeighborsMakeRoomInBothDirectionsAndCancelRestoresTheBoard() {
        let db = DB(path: ":memory:")
        let board = db.createBoard(name: "Ideas", colorHex: "#FF8A3D")
        for id in ["D", "C", "B", "A"] {
            db.upsert(Capture(kind: .text, contentHash: id), boardID: board.id)
        }
        let state = DrawerState()
        state.currentBoardID = board.id
        state.items = db.recent(boardID: board.id)
        state.selectSingle(1)
        let dragged = state.selectedItems
        state.previewPinMove(dragged, before: 3)
        XCTAssertEqual(state.displayedItems.map(\.contentHash), ["A", "C", "B", "D"])
        state.previewPinMove(dragged, before: 0)
        XCTAssertEqual(state.displayedItems.map(\.contentHash), ["B", "A", "C", "D"])
        state.cancelPinMove()
        XCTAssertEqual(state.displayedItems.map(\.contentHash), ["A", "B", "C", "D"])
        XCTAssertEqual(state.selectedItems, dragged)
        XCTAssertEqual(db.recent(boardID: board.id), state.items)
    }

    func testMovingTheFirstPageKeepsUnloadedPinsBehindItAndNewPinsAtTheFront() {
        let db = DB(path: ":memory:")
        let board = db.createBoard(name: "Ideas", colorHex: "#FF8A3D")
        for i in 1...5 {
            db.upsert(Capture(kind: .text, plainText: "Note \(i)", contentHash: "\(i)"), boardID: board.id)
        }
        let page = db.recent(boardID: board.id, limit: 3)
        XCTAssertTrue(db.savePinOrder(page.reversed().map(\.id), on: board.id))
        db.upsert(Capture(kind: .text, plainText: "New pin", contentHash: "new"), boardID: board.id)
        XCTAssertEqual(db.recent(boardID: board.id).map(\.contentHash), ["new", "3", "4", "5", "2", "1"])
        XCTAssertEqual(db.recent(boardID: board.id, offset: 4).map(\.contentHash), ["2", "1"])
        XCTAssertFalse(db.savePinOrder(page.map(\.id), on: board.id), "A stale drag mustn't displace the new pin")
    }

    func testReorderedPinsKeepTheirOrderAndDatesWhenTheBoardReopens() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("pins.db").path
        let saved: [ClipItem]
        let board: Board
        do {
            let db = DB(path: path)
            board = db.createBoard(name: "Ideas", colorHex: "#FF8A3D")
            for i in 1...4 {
                db.upsert(Capture(kind: .text, plainText: "Note \(i)", contentHash: "\(i):b\(board.id)"),
                          boardID: board.id, at: Date(timeIntervalSince1970: Double(i)))
            }
            let pins = db.recent(boardID: board.id)
            saved = [pins[1], pins[2], pins[0], pins[3]]
            XCTAssertTrue(db.savePinOrder(saved.map(\.id), on: board.id))
        }
        let reopened = DB(path: path)
        let pins = reopened.recent(boardID: board.id)
        XCTAssertEqual(pins.map(\.plainText), ["Note 3", "Note 2", "Note 4", "Note 1"])
        XCTAssertEqual(pins.map(\.createdAt), saved.map(\.createdAt))
        XCTAssertEqual(reopened.recent(matching: "note").map(\.plainText), ["Note 4", "Note 3", "Note 2", "Note 1"])
    }
}
