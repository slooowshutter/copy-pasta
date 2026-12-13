import AppKit
import SQLite3
import CryptoKit

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct ClipItem: Identifiable, Equatable {
    enum Kind: String {
        case text, link, image, file
    }

    let id: Int64
    let createdAt: Date
    let kind: Kind
    let plainText: String?
    let rtf: Data?
    let html: Data?
    let imagePath: String?
    let thumb: Data?
    let filePaths: [String]
    let sourceBundleID: String?
    let sourceAppName: String?
    let contentHash: String
    let charCount: Int
    let pixelW: Int
    let pixelH: Int
    /// Its name (⌘T), shown in the header instead of the kind; nil = none.
    var title: String? = nil
    /// Where this copy lives. A history card and its pins have separate ids and titles.
    var boardID: Int64?

    static func == (lhs: ClipItem, rhs: ClipItem) -> Bool { lhs.id == rhs.id }
}

struct Board: Identifiable, Equatable {
    let id: Int64
    var name: String
    var colorHex: String
}

/// What the clipboard watcher hands to the DB.
struct Capture {
    var kind: ClipItem.Kind
    var plainText: String?
    var rtf: Data?
    var html: Data?
    var imagePath: String?
    var thumb: Data?
    var filePaths: [String] = []
    var sourceBundleID: String?
    var sourceAppName: String?
    var contentHash: String
    var charCount: Int = 0
    var pixelW: Int = 0
    var pixelH: Int = 0
    var title: String?
}

/// ponytail: single-connection SQLite on the main thread. Fine for a clipboard
/// manager's write rate; move to a queue if it ever isn't.
final class DB {
    static let shared = DB(path: supportDir.appendingPathComponent("copypasta.db").path)

    static let supportDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CopyPasta", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let imagesDir: URL = {
        let dir = supportDir.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var db: OpaquePointer?

    init(path: String) {
        sqlite3_open(path, &db)
        exec("PRAGMA journal_mode=WAL")
        exec("""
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
        )
        """)
        exec("CREATE INDEX IF NOT EXISTS idx_items_created ON items(created_at DESC)")
        exec("""
        CREATE TABLE IF NOT EXISTS boards (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            color TEXT NOT NULL,
            sort_order INTEGER NOT NULL DEFAULT 0
        )
        """)
        // Migration from v0.1 schema; errors (column already exists) are ignored.
        exec("ALTER TABLE items ADD COLUMN board_id INTEGER")
        exec("ALTER TABLE items ADD COLUMN title TEXT")
        exec("ALTER TABLE items ADD COLUMN pin_position INTEGER")
        // Repair board items whose ":b<board>" hash suffix an earlier text edit dropped
        // (see updateText). OR IGNORE: if the repaired hash already exists, leave the row.
        exec("UPDATE OR IGNORE items SET content_hash = content_hash || ':b' || board_id WHERE board_id IS NOT NULL AND instr(content_hash, ':b') = 0")
        // Opening a tab reads its newest items straight from here. (Without it, finding a
        // board's items meant reading every row's board_id, the last column, past its
        // picture: all the thumbnails, about 100 MB with a few thousand items.)
        exec("CREATE INDEX IF NOT EXISTS idx_items_board_created ON items(board_id, created_at DESC)")
        exec("CREATE INDEX IF NOT EXISTS idx_pin_order ON items(board_id, \(Self.pinOrder)) WHERE board_id IS NOT NULL")
        createSearchIndex()

        // Search matches like the old in-memory filter did (localized, case-insensitive;
        // SQLite's LIKE only folds ASCII), but across all of history, not one page.
        sqlite3_create_function_v2(db, "copypasta_contains", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { ctx, _, argv in
            guard let haystack = sqlite3_value_text(argv?[0]), let needle = sqlite3_value_text(argv?[1]) else {
                sqlite3_result_int(ctx, 0)
                return
            }
            let found = String(cString: haystack).localizedCaseInsensitiveContains(String(cString: needle))
            sqlite3_result_int(ctx, found ? 1 : 0)
        }, nil, nil, nil)
    }

    deinit { sqlite3_close(db) }

    /// Search: a trigram index of the text, the title and the source app's name, so any part of a word
    /// is found without reading every item (that took 70-90 ms per keystroke with 5,000).
    /// SQLite keeps it up to date through triggers; built from the items the first time.
    /// Case-insensitive, like the search it replaces; queries under 3 characters scan.
    private(set) var hasSearchIndex = false

    private func createSearchIndex() {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT sql FROM sqlite_master WHERE name = 'items_fts'", -1, &stmt, nil)
        let existing = sqlite3_step(stmt) == SQLITE_ROW ? columnText(stmt, 0) : nil
        sqlite3_finalize(stmt)
        let existed = existing?.contains("title") == true
        if existing != nil, !existed {   // from before titles: built again with them
            exec("DROP TRIGGER IF EXISTS items_fts_insert; DROP TRIGGER IF EXISTS items_fts_delete; DROP TRIGGER IF EXISTS items_fts_update; DROP TABLE items_fts")
        }
        let sql = """
        CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
            plain_text, source_app_name, title, content='items', content_rowid='id', tokenize='trigram');
        CREATE TRIGGER IF NOT EXISTS items_fts_insert AFTER INSERT ON items BEGIN
            INSERT INTO items_fts(rowid, plain_text, source_app_name, title) VALUES (new.id, new.plain_text, new.source_app_name, new.title);
        END;
        CREATE TRIGGER IF NOT EXISTS items_fts_delete AFTER DELETE ON items BEGIN
            INSERT INTO items_fts(items_fts, rowid, plain_text, source_app_name, title)
            VALUES ('delete', old.id, old.plain_text, old.source_app_name, old.title);
        END;
        CREATE TRIGGER IF NOT EXISTS items_fts_update AFTER UPDATE OF plain_text, source_app_name, title ON items BEGIN
            INSERT INTO items_fts(items_fts, rowid, plain_text, source_app_name, title)
            VALUES ('delete', old.id, old.plain_text, old.source_app_name, old.title);
            INSERT INTO items_fts(rowid, plain_text, source_app_name, title) VALUES (new.id, new.plain_text, new.source_app_name, new.title);
        END;
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            plog("search index unavailable: \(String(cString: sqlite3_errmsg(db)))")   // search scans instead
            return
        }
        if !existed { exec("INSERT INTO items_fts(items_fts) VALUES ('rebuild')") }
        hasSearchIndex = true
    }

    /// The query as one FTS phrase: matches it anywhere in the text, quotes and all.
    static func searchPhrase(_ query: String) -> String {
        "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    // MARK: - Bind/read helpers

    private func bind(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(stmt, idx) }
    }

    private func bind(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Data?) {
        if let value {
            _ = value.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(value.count), SQLITE_TRANSIENT) }
        } else { sqlite3_bind_null(stmt, idx) }
    }

    private func columnText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        sqlite3_column_text(stmt, idx).map { String(cString: $0) }
    }

    private func columnData(_ stmt: OpaquePointer?, _ idx: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, idx) else { return nil }
        return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, idx)))
    }

    // MARK: - Operations

    /// Insert, or if the same content was copied before, bump it to the top.
    func upsert(_ c: Capture, boardID: Int64? = nil, at date: Date = Date()) {
        let sql = """
        INSERT INTO items (created_at, kind, plain_text, rtf, html, image_path, thumb, file_paths,
                           source_bundle_id, source_app_name, content_hash, char_count, pixel_w, pixel_h, board_id, title)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(content_hash) DO UPDATE SET
            created_at = MAX(created_at, excluded.created_at),
            title = COALESCE(title, excluded.title),
            source_bundle_id = CASE WHEN excluded.created_at >= created_at THEN excluded.source_bundle_id ELSE source_bundle_id END,
            source_app_name = CASE WHEN excluded.created_at >= created_at THEN excluded.source_app_name ELSE source_app_name END
        """   // (a copy now is always the newest; an older one, from PasteImport, mustn't move an item back)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
        bind(stmt, 2, c.kind.rawValue)
        bind(stmt, 3, c.plainText)
        bind(stmt, 4, c.rtf)
        bind(stmt, 5, c.html)
        bind(stmt, 6, c.imagePath)
        bind(stmt, 7, c.thumb)
        bind(stmt, 8, c.filePaths.isEmpty ? nil : c.filePaths.joined(separator: "\n"))
        bind(stmt, 9, c.sourceBundleID)
        bind(stmt, 10, c.sourceAppName)
        bind(stmt, 11, c.contentHash)
        sqlite3_bind_int64(stmt, 12, Int64(c.charCount))
        sqlite3_bind_int64(stmt, 13, Int64(c.pixelW))
        sqlite3_bind_int64(stmt, 14, Int64(c.pixelH))
        if let boardID { sqlite3_bind_int64(stmt, 15, boardID) } else { sqlite3_bind_null(stmt, 15) }
        bind(stmt, 16, c.title)
        sqlite3_step(stmt)
    }

    /// ⌘T: one title for every given item; nil takes it off.
    func setTitle(_ title: String?, for ids: [Int64]) {
        guard !ids.isEmpty else { return }
        var stmt: OpaquePointer?
        let sql = "UPDATE items SET title = ? WHERE id IN (\(ids.map(String.init).joined(separator: ",")))"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, title)
        sqlite3_step(stmt)
    }

    /// Replace an item's text (plain only — drops any rtf/html richness). Recomputes
    /// the content hash so future dedup matches the new text, keeping a pinned item's
    /// board suffix (without it, the next copy of that text would bump the pinned item
    /// instead of landing in history). If the new hash would collide with another item
    /// (content_hash is UNIQUE), keeps the old hash so the edit still saves.
    func updateText(_ item: ClipItem, to text: String) {
        let boardSuffix = String(item.contentHash.dropFirst(Self.baseHash(item.contentHash).count))
        if !writeText(item.id, text: text, hash: sha256(Data(text.utf8)) + boardSuffix) {
            writeText(item.id, text: text, hash: nil)
        }
    }

    @discardableResult
    private func writeText(_ id: Int64, text: String, hash: String?) -> Bool {
        let sql = hash == nil
            ? "UPDATE items SET plain_text = ?, char_count = ?, rtf = NULL, html = NULL WHERE id = ?"
            : "UPDATE items SET plain_text = ?, char_count = ?, rtf = NULL, html = NULL, content_hash = ? WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, text)
        sqlite3_bind_int64(stmt, 2, Int64(text.count))
        if let hash {
            bind(stmt, 3, hash)
            sqlite3_bind_int64(stmt, 4, id)
        } else {
            sqlite3_bind_int64(stmt, 3, id)
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // SQLite puts NULLs first. Newly pinned cards arrive at the front in date
    // order, and boards that haven't been rearranged keep their original order.
    private static let pinOrder = "pin_position ASC, created_at DESC, id DESC"

    /// Browsing stays in one tab. A search covers history and every pinboard,
    /// with exact titles first, then partial titles, then text and app matches.
    func recent(boardID: Int64? = nil, matching query: String = "", limit: Int = 200, offset: Int = 0) -> [ClipItem] {
        let indexed = hasSearchIndex && query.count >= 3
        let filter: String
        let order: String
        if query.isEmpty {
            filter = boardID == nil ? "board_id IS NULL" : "board_id = ?"
            order = boardID == nil ? "created_at DESC, id DESC" : Self.pinOrder
        } else {
            // ?1 is literal text, ?2 is the quoted FTS phrase. Rank before paging.
            filter = indexed
                ? "id IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?2)"
                : "copypasta_contains(title, ?1) OR copypasta_contains(plain_text, ?1) OR copypasta_contains(source_app_name, ?1)"
            order = """
            CASE WHEN title = ?1 COLLATE NOCASE THEN 0
                 WHEN copypasta_contains(title, ?1) THEN 1 ELSE 2 END,
            created_at DESC, id DESC
            """
        }
        let sql = """
        SELECT id, created_at, kind, plain_text, rtf, html, image_path, thumb, file_paths,
               source_bundle_id, source_app_name, content_hash, char_count, pixel_w, pixel_h, title, board_id
        FROM items WHERE \(filter)
        ORDER BY \(order) LIMIT ? OFFSET ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if !query.isEmpty {
            bind(stmt, 1, query)
            if indexed { bind(stmt, 2, Self.searchPhrase(query)) }
        } else if let boardID {
            sqlite3_bind_int64(stmt, 1, boardID)
        }
        let last = sqlite3_bind_parameter_count(stmt)
        sqlite3_bind_int64(stmt, last - 1, Int64(limit))
        sqlite3_bind_int64(stmt, last, Int64(offset))
        var items: [ClipItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            items.append(ClipItem(
                id: sqlite3_column_int64(stmt, 0),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                kind: ClipItem.Kind(rawValue: columnText(stmt, 2) ?? "text") ?? .text,
                plainText: columnText(stmt, 3),
                rtf: columnData(stmt, 4),
                html: columnData(stmt, 5),
                imagePath: columnText(stmt, 6),
                thumb: columnData(stmt, 7),
                filePaths: columnText(stmt, 8).map { $0.components(separatedBy: "\n") } ?? [],
                sourceBundleID: columnText(stmt, 9),
                sourceAppName: columnText(stmt, 10),
                contentHash: columnText(stmt, 11) ?? "",
                charCount: Int(sqlite3_column_int64(stmt, 12)),
                pixelW: Int(sqlite3_column_int64(stmt, 13)),
                pixelH: Int(sqlite3_column_int64(stmt, 14)),
                title: columnText(stmt, 15),
                boardID: sqlite3_column_type(stmt, 16) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 16)
            ))
        }
        return items
    }

    func delete(_ item: ClipItem) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM items WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, item.id)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        // The same image file can back both a history row and pinned copies.
        if let path = item.imagePath { removeImageIfOrphan(path) }
    }

    /// Clears the rolling history; pinned board items survive.
    func clearAll() {
        exec("DELETE FROM items WHERE board_id IS NULL")
        pruneOrphanImages()
    }

    /// Keep at most `max` history items; boards are exempt.
    func trim(max: Int = 10000) {
        let sql = "SELECT id, image_path FROM items WHERE board_id IS NULL ORDER BY created_at DESC LIMIT -1 OFFSET ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, Int64(max))
        var ids: [Int64] = []
        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(stmt, 0))
            if let path = columnText(stmt, 1) { paths.append(path) }
        }
        sqlite3_finalize(stmt)
        guard !ids.isEmpty else { return }
        exec("DELETE FROM items WHERE id IN (\(ids.map(String.init).joined(separator: ",")))")
        paths.forEach(removeImageIfOrphan)
    }

    /// Delete history items older than `interval` seconds; boards exempt.
    /// `interval == .infinity` (Keep History = Forever) is a no-op.
    func pruneHistory(olderThan interval: TimeInterval) {
        guard interval.isFinite else { return }
        let cutoff = Date().timeIntervalSince1970 - interval
        let sql = "SELECT id, image_path FROM items WHERE board_id IS NULL AND created_at < ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(stmt, 1, cutoff)
        var ids: [Int64] = []
        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(stmt, 0))
            if let path = columnText(stmt, 1) { paths.append(path) }
        }
        sqlite3_finalize(stmt)
        guard !ids.isEmpty else { return }
        exec("DELETE FROM items WHERE id IN (\(ids.map(String.init).joined(separator: ",")))")
        paths.forEach(removeImageIfOrphan)
    }

    private func removeImageIfOrphan(_ path: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM items WHERE image_path = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, path)
        if sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_int64(stmt, 0) == 0 {
            try? FileManager.default.removeItem(at: DB.imagesDir.appendingPathComponent(path))
        }
    }

    private func pruneOrphanImages() {
        var referenced = Set<String>()
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT DISTINCT image_path FROM items WHERE image_path IS NOT NULL", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let path = columnText(stmt, 0) { referenced.insert(path) }
            }
        }
        sqlite3_finalize(stmt)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: DB.imagesDir.path)) ?? []
        for file in files where !referenced.contains(file) {
            try? FileManager.default.removeItem(at: DB.imagesDir.appendingPathComponent(file))
        }
    }

    /// One-time: rebuild every stored thumbnail from its full-res PNG on disk at
    /// the new higher resolution. Guarded so it runs once per thumbnail version.
    func regenerateThumbnailsIfNeeded() {
        let key = "thumbnailVersion"
        guard UserDefaults.standard.integer(forKey: key) < 2 else { return }

        var rows: [(Int64, String)] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id, image_path FROM items WHERE image_path IS NOT NULL", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let path = columnText(stmt, 1) { rows.append((sqlite3_column_int64(stmt, 0), path)) }
            }
        }
        sqlite3_finalize(stmt)

        for (id, path) in rows {
            guard let data = try? Data(contentsOf: DB.imagesDir.appendingPathComponent(path)),
                  let thumb = makeThumbnail(data) else { continue }
            var up: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE items SET thumb = ? WHERE id = ?", -1, &up, nil) == SQLITE_OK {
                bind(up, 1, thumb)
                sqlite3_bind_int64(up, 2, id)
                sqlite3_step(up)
            }
            sqlite3_finalize(up)
        }
        UserDefaults.standard.set(2, forKey: key)
        plog("regenerated \(rows.count) thumbnails")
    }

    // MARK: - Boards

    func boards() -> [Board] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, name, color FROM boards ORDER BY sort_order, id", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var result: [Board] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(Board(
                id: sqlite3_column_int64(stmt, 0),
                name: columnText(stmt, 1) ?? "Untitled",
                colorHex: columnText(stmt, 2) ?? "#4D8DFF"
            ))
        }
        return result
    }

    @discardableResult
    func createBoard(name: String, colorHex: String) -> Board {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO boards (name, color, sort_order) VALUES (?, ?, (SELECT IFNULL(MAX(sort_order), 0) + 1 FROM boards))"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bind(stmt, 1, name)
            bind(stmt, 2, colorHex)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return Board(id: sqlite3_last_insert_rowid(db), name: name, colorHex: colorHex)
    }

    func renameBoard(_ id: Int64, to name: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE boards SET name = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, name)
        sqlite3_bind_int64(stmt, 2, id)
        sqlite3_step(stmt)
    }

    func recolorBoard(_ id: Int64, to colorHex: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE boards SET color = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, colorHex)
        sqlite3_bind_int64(stmt, 2, id)
        sqlite3_step(stmt)
    }

    func deleteBoard(_ id: Int64) {
        exec("DELETE FROM items WHERE board_id = \(id)")
        exec("DELETE FROM boards WHERE id = \(id)")
        pruneOrphanImages()
    }

    /// Pinning copies the item into the board; the history row keeps rolling independently.
    func pin(_ item: ClipItem, to boardID: Int64) {
        // per-board hash → re-pin dedups within the board
        upsert(capture(of: item, hash: Self.baseHash(item.contentHash) + ":b\(boardID)"), boardID: boardID)
    }

    /// Commit the drop in one transaction. Copy dates and search ranking stay intact.
    func savePinOrder(_ ids: [Int64], on boardID: Int64) -> Bool {
        guard !ids.isEmpty else { return false }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return false }
        var committed = false
        defer { if !committed { exec("ROLLBACK") } }

        // The drawer can have just the first page. Keep the rest behind it
        // without fetching their thumbnails, and reject a stale or mixed list.
        var read: OpaquePointer?
        let query = "SELECT id, pin_position FROM items WHERE board_id = ? ORDER BY \(Self.pinOrder)"
        guard sqlite3_prepare_v2(db, query, -1, &read, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(read) }
        sqlite3_bind_int64(read, 1, boardID)
        var current: [Int64] = []
        var positions: [Int64: Int64] = [:]
        while sqlite3_step(read) == SQLITE_ROW {
            let id = sqlite3_column_int64(read, 0)
            current.append(id)
            if sqlite3_column_type(read, 1) != SQLITE_NULL { positions[id] = sqlite3_column_int64(read, 1) }
        }
        guard sqlite3_reset(read) == SQLITE_OK, current.count >= ids.count,
              Set(current.prefix(ids.count)) == Set(ids) else { return false }
        current.replaceSubrange(0..<ids.count, with: ids)

        var stmt: OpaquePointer?
        let sql = "UPDATE items SET pin_position = ? WHERE id = ? AND board_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 3, boardID)
        for (index, id) in current.enumerated() where positions[id] != Int64(index) {
            sqlite3_bind_int64(stmt, 1, Int64(index))
            sqlite3_bind_int64(stmt, 2, id)
            guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }
            sqlite3_reset(stmt)
        }
        committed = sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK
        return committed
    }

    /// Copying an item out of the panel moves it to the top of history, like a fresh
    /// copy would — but keeps its original source app, where the watcher would credit
    /// whichever app happens to be frontmost. (From a board, this adds it to history.)
    func bumpToHistory(_ item: ClipItem) {
        upsert(capture(of: item, hash: Self.baseHash(item.contentHash)))
    }

    private func capture(of item: ClipItem, hash: String) -> Capture {
        Capture(
            kind: item.kind,
            plainText: item.plainText,
            rtf: item.rtf,
            html: item.html,
            imagePath: item.imagePath,
            thumb: item.thumb,
            filePaths: item.filePaths,
            sourceBundleID: item.sourceBundleID,
            sourceAppName: item.sourceAppName,
            contentHash: hash,
            charCount: item.charCount,
            pixelW: item.pixelW,
            pixelH: item.pixelH,
            title: item.title
        )
    }

    /// Board copies carry a ":b<boardID>" hash suffix so the same content can sit in
    /// history and in each board without tripping content_hash's UNIQUE constraint.
    private static func baseHash(_ hash: String) -> String {
        hash.components(separatedBy: ":b").first ?? hash
    }

    // MARK: - Pasteboard write-back

    func copyToPasteboard(_ item: ClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.kind {
        case .text, .link:
            if let s = item.plainText { pb.setString(s, forType: .string) }
            if let rtf = item.rtf { pb.setData(rtf, forType: .rtf) }
            if let html = item.html { pb.setData(html, forType: .html) }
        case .image:
            if let path = item.imagePath,
               let data = try? Data(contentsOf: DB.imagesDir.appendingPathComponent(path)) {
                pb.setData(data, forType: .png)
                if let tiff = NSImage(data: data)?.tiffRepresentation {
                    pb.setData(tiff, forType: .tiff)
                }
            }
        case .file:
            let urls = item.filePaths.map { NSURL(fileURLWithPath: $0) }
            if !urls.isEmpty { pb.writeObjects(urls) }
        }
    }

    /// Several items at once. The texts (and links) join into one, in order, separated
    /// by blank lines, since an app reads a single text off the clipboard. Images and
    /// files ride along as one file each, the way Finder copies several files: an app
    /// that takes both (Slack, Mail, a browser) inserts the text and attaches the files.
    func copyToPasteboard(_ items: [ClipItem]) {
        let texts = items.filter { $0.kind == .text || $0.kind == .link }.compactMap(\.plainText)
        var entries: [NSPasteboardItem] = []
        if !texts.isEmpty {
            let entry = NSPasteboardItem()
            entry.setString(texts.joined(separator: "\n\n"), forType: .string)
            entries.append(entry)
        }
        for item in items {
            switch item.kind {
            case .text, .link: break
            case .image: if let url = exportedImageURL(item) { entries.append(Self.fileEntry(url)) }
            case .file: entries += item.filePaths.map { Self.fileEntry(URL(fileURLWithPath: $0)) }
            }
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(entries)
    }

    private static func fileEntry(_ url: URL) -> NSPasteboardItem {
        let entry = NSPasteboardItem()
        entry.setString(url.absoluteString, forType: .fileURL)
        return entry
    }

    /// What a card carries when dragged out of the panel.
    func itemProvider(for item: ClipItem) -> NSItemProvider {
        switch item.kind {
        case .text:
            return NSItemProvider(object: (item.plainText ?? "") as NSString)
        case .link:
            let text = item.plainText ?? ""
            let provider = NSItemProvider(object: text as NSString)
            if let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                provider.registerObject(url as NSURL, visibility: .all)
            }
            return provider
        case .image:
            return exportedImageURL(item).map { NSItemProvider(object: $0 as NSURL) } ?? NSItemProvider()
        case .file:
            return item.filePaths.first.map { NSItemProvider(object: URL(fileURLWithPath: $0) as NSURL) } ?? NSItemProvider()
        }
    }

    /// The image as a file with a readable name ("Image 2026-11-21 at 10.32.15.png"),
    /// for pasting or dropping it as a file: the stored one is named by its hash. A hard
    /// link in a private temp folder, so it costs no space, and Finder moving it on a
    /// drop leaves the stored image in place.
    func exportedImageURL(_ item: ClipItem) -> URL? {
        guard let path = item.imagePath else { return nil }
        let source = DB.imagesDir.appendingPathComponent(path)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CopyPasta/\(item.id)", isDirectory: true)
        let url = dir.appendingPathComponent("Image \(Self.fileDate.string(from: item.createdAt)).png")
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return url }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if (try? fm.linkItem(at: source, to: url)) != nil || (try? fm.copyItem(at: source, to: url)) != nil {
            return url
        }
        return fm.fileExists(atPath: source.path) ? source : nil
    }

    private static let fileDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()
}

func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Lightweight diagnostic log at ~/Library/Application Support/CopyPasta/copypasta.log.
func plog(_ msg: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date()))  \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    let url = DB.supportDir.appendingPathComponent("copypasta.log")
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}
