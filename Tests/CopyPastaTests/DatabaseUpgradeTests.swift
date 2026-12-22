import SQLite3
import XCTest
@testable import CopyPasta

/// An update opens the history an older version wrote, on everybody's Mac, and there's no going
/// back to that version. Before the tables in Database.swift change, the way the last release
/// makes them comes here, with a test like this one.
final class DatabaseUpgradeTests: XCTestCase {
    /// `git show v0.1.1:Sources/CopyPasta/Database.swift`, the first published release: no titles,
    /// no pin order.
    private let v0_1_1 = """
    PRAGMA journal_mode=WAL;
    CREATE TABLE IF NOT EXISTS items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at REAL NOT NULL,
        kind TEXT NOT NULL,
        plain_text TEXT,
        rtf BLOB,
        html BLOB,
        image_path TEXT,
        thumb BLOB,
        file_paths TEXT,
        source_bundle_id TEXT,
        source_app_name TEXT,
        content_hash TEXT UNIQUE NOT NULL,
        char_count INTEGER NOT NULL DEFAULT 0,
        pixel_w INTEGER NOT NULL DEFAULT 0,
        pixel_h INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_items_created ON items(created_at DESC);
    CREATE TABLE IF NOT EXISTS boards (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        color TEXT NOT NULL,
        sort_order INTEGER NOT NULL DEFAULT 0
    );
    ALTER TABLE items ADD COLUMN board_id INTEGER;
    CREATE INDEX IF NOT EXISTS idx_items_board_created ON items(board_id, created_at DESC);
    CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
        plain_text, source_app_name, content='items', content_rowid='id', tokenize='trigram');
    CREATE TRIGGER IF NOT EXISTS items_fts_insert AFTER INSERT ON items BEGIN
        INSERT INTO items_fts(rowid, plain_text, source_app_name) VALUES (new.id, new.plain_text, new.source_app_name);
    END;
    CREATE TRIGGER IF NOT EXISTS items_fts_delete AFTER DELETE ON items BEGIN
        INSERT INTO items_fts(items_fts, rowid, plain_text, source_app_name)
        VALUES ('delete', old.id, old.plain_text, old.source_app_name);
    END;
    CREATE TRIGGER IF NOT EXISTS items_fts_update AFTER UPDATE OF plain_text, source_app_name ON items BEGIN
        INSERT INTO items_fts(items_fts, rowid, plain_text, source_app_name)
        VALUES ('delete', old.id, old.plain_text, old.source_app_name);
        INSERT INTO items_fts(rowid, plain_text, source_app_name) VALUES (new.id, new.plain_text, new.source_app_name);
    END;
    """

    /// 25 items: 18 notes and one of each other kind in the history, 3 pins. The last pin lost its
    /// ":b<board>" to a text edit, which an early version did.
    private let items = """
    INSERT INTO boards (name, color, sort_order) VALUES ('Prompts', '#FF8A3D', 1), ('Code', '#3DBF6B', 2);
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 18)
        INSERT INTO items (created_at, kind, plain_text, source_bundle_id, source_app_name, content_hash, char_count)
        SELECT 1764000000.25 + i, 'text', 'Old note ' || i || ': "déjà vu" 🍝' || char(10) || 'it''s here', 'com.apple.Notes', 'Notes', 'note' || i, 33 FROM n;
    INSERT INTO items (created_at, kind, plain_text, rtf, html, image_path, thumb, file_paths, source_app_name, content_hash, char_count, pixel_w, pixel_h, board_id) VALUES
        (1764000101, 'text', 'Rich text', x'7B5C72746631007D', x'3C623E003C2F623E', NULL, NULL, NULL, 'Pages', 'rich', 9, 0, 0, NULL),
        (1764000102, 'link', 'https://pasteapp.io/help', NULL, NULL, NULL, NULL, NULL, 'Safari', 'link', 24, 0, 0, NULL),
        (1764000103, 'image', NULL, NULL, NULL, 'cafe.png', x'89504E470D0A1A0A00', NULL, 'Preview', 'cafe', 0, 6016, 3384, NULL),
        (1764000104, 'file', 'a.txt, b.txt', NULL, NULL, NULL, NULL, '/tmp/a.txt' || char(10) || '/tmp/b.txt', 'Finder', 'files', 12, 0, 0, NULL),
        (1764000105, 'text', 'Pinned prompt', NULL, NULL, NULL, NULL, NULL, 'Notes', 'prompt:b1', 13, 0, 0, 1),
        (1764000106, 'image', NULL, NULL, NULL, 'cafe.png', x'89504E470D0A1A0A00', NULL, 'Preview', 'cafe:b1', 0, 6016, 3384, 1),
        (1764000107, 'text', 'let edited = true', NULL, NULL, NULL, NULL, NULL, 'Xcode', 'edited', 17, 0, 0, 2);
    """

    /// Every value v0.1.1 saved for an item, as SQL writes it, pictures and formatting included.
    private let saved = "SELECT " + ["id", "created_at", "kind", "plain_text", "rtf", "html", "image_path", "thumb",
                                     "file_paths", "source_bundle_id", "source_app_name", "content_hash",
                                     "char_count", "pixel_w", "pixel_h", "board_id"]
        .map { "quote(\($0))" }.joined(separator: " || ' ' || ") + " FROM items ORDER BY id"
    private let boards = "SELECT id || name || color || sort_order FROM boards ORDER BY id"

    func testAHistoryFromTheFirstReleaseSurvivesTheUpdate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("copypasta.db").path

        // The app never closes its database, so an update finds the last copies in the -wal file.
        let old = folder.appendingPathComponent("old.db").path
        let before: [String], boardsBefore: [String]
        do {
            let db = try SQLite(old)
            try db.run(v0_1_1)
            try db.run(items)
            before = try db.rows(saved)
            boardsBefore = try db.rows(boards)
            for suffix in ["", "-wal"] { try FileManager.default.copyItem(atPath: old + suffix, toPath: path + suffix) }
        }
        XCTAssertEqual(before.count, 25)

        let note: ClipItem, pins: [ClipItem]
        do {
            let db = DB(path: path)
            XCTAssertEqual(try SQLite(path).rows(saved), before.map { $0.replacingOccurrences(of: "'edited'", with: "'edited:b2'") })
            XCTAssertEqual(try SQLite(path).rows(boards), boardsBefore)

            // What the app shows: the history newest first, each board's pins, nothing twice.
            XCTAssertEqual(db.recent().map(\.contentHash), ["files", "cafe", "link", "rich"] + (1...18).reversed().map { "note\($0)" })
            XCTAssertEqual(db.boards().map(\.name), ["Prompts", "Code"])
            pins = db.recent(boardID: 1)
            XCTAssertEqual(pins.map(\.contentHash), ["cafe:b1", "prompt:b1"])
            XCTAssertEqual(db.recent(boardID: 2).map(\.plainText), ["let edited = true"])

            // Old items are found, and take what's new since: a title, a place on their board.
            XCTAssertTrue(db.hasSearchIndex)
            note = try XCTUnwrap(db.recent(matching: "NOTE 7: \"déjà").first)
            XCTAssertEqual(note.plainText, "Old note 7: \"déjà vu\" 🍝\nit's here")
            db.setTitle("Groceries", for: [note.id])
            XCTAssertTrue(db.savePinOrder(pins.reversed().map(\.id), on: 1))
        }

        // The next launches change nothing more.
        let everything = "SELECT quote(title) || quote(pin_position) || " + saved.dropFirst("SELECT ".count)
        let schema = "SELECT name || sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name"
        let updated = try SQLite(path).rows(everything) + SQLite(path).rows(schema)
        for _ in 1...2 {
            let db = DB(path: path)
            XCTAssertEqual(db.recent(matching: "groceries").map(\.id), [note.id])
            XCTAssertEqual(db.recent(boardID: 1).map(\.id), pins.reversed().map(\.id))
        }
        XCTAssertEqual(try SQLite(path).rows(everything) + SQLite(path).rows(schema), updated)
        XCTAssertEqual(try SQLite(path).rows("PRAGMA integrity_check"), ["ok"])
        try SQLite(path).run("INSERT INTO items_fts(items_fts, rank) VALUES ('integrity-check', 1)") // the search index matches the items
    }
}

/// Its own connection, so what's checked is what's in the file.
private final class SQLite {
    private var db: OpaquePointer?

    init(_ path: String) throws {
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw failure }
    }

    deinit { sqlite3_close(db) }

    private var failure: NSError {
        NSError(domain: "SQLite", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }

    func run(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    /// The first column of each row.
    func rows(_ sql: String) throws -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw failure }
        defer { sqlite3_finalize(stmt) }
        var rows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "NULL") }
        return rows
    }
}
