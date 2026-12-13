import XCTest
@testable import CopyPasta

final class CardSearchTests: XCTestCase {
    private let db = DB(path: ":memory:")

    func testEveryTabFindsTitlesTextAndSourceAppsAndClearingRestoresItsCards() {
        let a = db.createBoard(name: "Prompts", colorHex: "#FF8A3D")
        let b = db.createBoard(name: "Notes", colorHex: "#4D8DFF")
        db.upsert(Capture(kind: .image, contentHash: "first", title: "Classic editor prompt"), boardID: a.id)
        db.upsert(Capture(kind: .text, plainText: "Try the editor", contentHash: "second"), boardID: b.id)
        db.upsert(Capture(kind: .text, plainText: "A draft", sourceAppName: "Editor", contentHash: "third"))

        for start: Int64? in [nil, a.id, b.id] {
            let results = db.recent(boardID: start, matching: "eDitOr")
            XCTAssertEqual(results.map(\.contentHash), ["first", "third", "second"])
            XCTAssertEqual(results.map(\.boardID), [a.id, nil, b.id])
            XCTAssertEqual(db.recent(boardID: start, matching: "CLassic editor PROMPT").map(\.contentHash), ["first"])
            XCTAssertEqual(db.recent(boardID: start, matching: "ry th").map(\.contentHash), ["second"])
            XCTAssertEqual(db.recent(boardID: start, matching: "draft").map(\.contentHash), ["third"])
        }
        XCTAssertEqual(db.recent().map(\.contentHash), ["third"])
        XCTAssertEqual(db.recent(boardID: a.id).map(\.contentHash), ["first"])
        XCTAssertEqual(db.recent(boardID: b.id).map(\.contentHash), ["second"])
    }

    func testShortAndQuotedQueriesFindRenamedPinsWithoutChangingHistory() throws {
        let board = db.createBoard(name: "Notes", colorHex: "#4D8DFF")
        db.upsert(Capture(kind: .text, plainText: "hello", contentHash: "shared"))
        let original = try XCTUnwrap(db.recent().first)
        db.pin(original, to: board.id)
        let pin = try XCTUnwrap(db.recent(boardID: board.id).first)
        db.setTitle("QZ \"tip\"", for: [pin.id])
        for query in ["q", "qz", "z \"tip\"", "TIP"] {
            XCTAssertEqual(db.recent(matching: query).map(\.id), [pin.id])
        }
        XCTAssertEqual(Set(db.recent(matching: "hello").map(\.id)), [original.id, pin.id])
        XCTAssertNil(db.recent().first?.title)
        db.setTitle(nil, for: [pin.id])
        XCTAssertTrue(db.recent(matching: "tip").isEmpty)
    }

    func testTitlesOutrankNewerBodyMatchesAndPagingIsStableAcrossBoards() {
        let board = db.createBoard(name: "Examples", colorHex: "#FF8A3D")
        let date = Date()
        db.upsert(Capture(kind: .link, contentHash: "exact", title: "Example"), boardID: board.id, at: date)
        db.upsert(Capture(kind: .link, contentHash: "partial", title: "My example"), at: date)
        for i in 0...DrawerState.pageSize {
            db.upsert(Capture(kind: .text, plainText: "example \(i)", contentHash: "\(i)"),
                      boardID: i.isMultiple(of: 2) ? board.id : nil, at: date.addingTimeInterval(10))
        }
        let first = db.recent(boardID: board.id, matching: "example", limit: DrawerState.pageSize)
        let rest = db.recent(boardID: board.id, matching: "example", limit: DrawerState.pageSize, offset: first.count)
        XCTAssertEqual(first.count, DrawerState.pageSize)
        XCTAssertEqual((first + rest).map(\.contentHash), ["exact", "partial"] + (0...DrawerState.pageSize).reversed().map(String.init))
    }
}
