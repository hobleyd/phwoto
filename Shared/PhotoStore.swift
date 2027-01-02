import Foundation
import SQLite3

enum PhotoOrder: String, Codable, CaseIterable, Sendable {
    case shuffle, newest, oldest
}

struct PhotoFilter: Hashable, Sendable {
    var search = ""
    var order = PhotoOrder.shuffle
    var includeScreenshots = true
}

/// A photo plus its position in the chosen order. The position is stable when
/// other photos are added or deleted, so it can be used to resume a rotation.
struct PhotoItem: Codable, Equatable, Sendable {
    var id: String
    var key: Double
    var created: Date?
}

/// What the app knows about a photo from PhotoKit alone.
struct PhotoRecord {
    var id: String
    var created: Date?
    var keywords: String
    var isScreenshot: Bool
    var cell: String?
}

/// The search index, shared between the app (which writes) and the widget (which only reads).
///
/// Veyra (the music app) reads it too, over the same app group, to find photos
/// of what a song mentions (its App/Visualizer/PhwotoIndex.swift). It relies on
/// `photos(n, id, screenshot)` and the full-text `search` table with rowid =
/// photos.n: change those, and change Veyra's reader with them.
final class PhotoStore: @unchecked Sendable {
    static let appGroup = "group.au.com.sharpblue.phwoto"

    /// Raise this when the labelling rules change, so every photo is labelled again.
    private static let labelVersion = 1

    static var sharedURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("index.sqlite")
    }

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Returns nil if the file can't be opened, or doesn't exist and `create` is false.
    init?(url: URL?, create: Bool) {
        guard let url else { return nil }
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 3000)
        if create {
            run("PRAGMA journal_mode = WAL")
            run("""
                CREATE TABLE IF NOT EXISTS photos(
                    n INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, shuffle INTEGER NOT NULL,
                    created REAL NOT NULL, keywords TEXT NOT NULL, screenshot INTEGER NOT NULL,
                    cell TEXT, labels TEXT)
                """)
            run("CREATE INDEX IF NOT EXISTS photos_shuffle ON photos(shuffle, id)")
            run("CREATE INDEX IF NOT EXISTS photos_created ON photos(created, id)")
            run("CREATE INDEX IF NOT EXISTS photos_cell ON photos(cell)")
            run("CREATE TABLE IF NOT EXISTS places(cell TEXT PRIMARY KEY, name TEXT NOT NULL)")
            if query("SELECT 1 FROM sqlite_master WHERE name = 'albums'", [], { _ in true }).isEmpty {
                run("CREATE TABLE albums(name TEXT PRIMARY KEY)")
                // Older versions didn't separate the parts of a place name, so look them up again.
                run("DELETE FROM places")
            }
            run("CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(text, tokenize = 'porter unicode61 remove_diacritics 2')")
            if query("PRAGMA user_version", [], { Int(sqlite3_column_int64($0, 0)) }).first != Self.labelVersion {
                run("UPDATE photos SET labels = NULL")
                run("PRAGMA user_version = \(Self.labelVersion)")
            }
        }
    }

    deinit { sqlite3_close(db) }

    // MARK: Reading

    /// The next `limit` photos after `cursor`, wrapping to the start once every match has been used.
    func next(after cursor: PhotoItem?, filter: PhotoFilter, limit: Int) -> [PhotoItem] {
        var found: [PhotoItem] = []
        var cursor = cursor
        while found.count < limit {
            let page = matches(filter, after: cursor, limit: limit - found.count)
            if page.isEmpty {
                if cursor == nil { break }
                cursor = nil
            } else {
                found += page
                cursor = page.last
            }
        }
        return found
    }

    func matches(_ filter: PhotoFilter, after cursor: PhotoItem? = nil, limit: Int) -> [PhotoItem] {
        let key = switch filter.order {
            case .shuffle: "shuffle"
            case .newest: "-created"
            case .oldest: "created"
        }
        var (conditions, values) = conditions(filter)
        if let cursor {
            conditions.append("(\(key), id) > (?, ?)")
            values += [cursor.key, cursor.id]
        }
        return query("SELECT id, \(key), created FROM photos WHERE \(conditions.joined(separator: " AND ")) ORDER BY \(key), id LIMIT ?",
                     values + [limit]) { row in
            let created = sqlite3_column_double(row, 2)
            return PhotoItem(id: Self.text(row, 0) ?? "", key: sqlite3_column_double(row, 1),
                             created: created == 0 ? nil : Date(timeIntervalSince1970: created))
        }
    }

    func count(_ filter: PhotoFilter = PhotoFilter()) -> Int {
        let (conditions, values) = conditions(filter)
        return query("SELECT count(*) FROM photos WHERE \(conditions.joined(separator: " AND "))", values) {
            Int(sqlite3_column_int64($0, 0))
        }.first ?? 0
    }

    func unlabelledCount() -> Int {
        query("SELECT count(*) FROM photos WHERE labels IS NULL") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    func unlabelled(limit: Int) -> [String] {
        query("SELECT id FROM photos WHERE labels IS NULL ORDER BY created DESC LIMIT ?", [limit]) { Self.text($0, 0) ?? "" }
    }

    func unnamedCells() -> [String] {
        query("""
            SELECT cell FROM photos WHERE cell IS NOT NULL AND cell NOT IN (SELECT cell FROM places)
            GROUP BY cell ORDER BY count(*) DESC
            """) { Self.text($0, 0) ?? "" }
    }

    /// Labels found in the most photos, for search suggestions.
    func commonLabels(limit: Int) -> [String] {
        var counts: [String: Int] = [:]
        // Counted row by row, because the widget has little memory.
        _ = query("SELECT labels FROM photos WHERE labels IS NOT NULL AND labels != ''") { row in
            for label in (Self.text(row, 0) ?? "").split(separator: ",") { counts[String(label), default: 0] += 1 }
        }
        return counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(limit).map(\.key)
    }

    func albumNames() -> [String] {
        query("SELECT name FROM albums ORDER BY name") { Self.text($0, 0) ?? "" }
    }

    /// Every suburb, city, state and country with photos.
    func placeNames() -> [String] {
        let rows = query("SELECT name FROM places") { Self.text($0, 0) ?? "" }
        return Set(rows.flatMap { $0.components(separatedBy: ", ") }).subtracting([""]).sorted()
    }

    func dateRange() -> (oldest: Date, newest: Date)? {
        // Photos without a date are stored as 0.
        query("SELECT min(created), max(created) FROM photos WHERE created != 0 HAVING count(*) > 0") {
            (Date(timeIntervalSince1970: sqlite3_column_double($0, 0)), Date(timeIntervalSince1970: sqlite3_column_double($0, 1)))
        }.first
    }

    private func conditions(_ filter: PhotoFilter) -> ([String], [Any?]) {
        var conditions = ["1"], values: [Any?] = []
        if !filter.includeScreenshots { conditions.append("screenshot = 0") }
        if let match = Self.matchExpression(filter.search) {
            conditions.append("n IN (SELECT rowid FROM search WHERE search MATCH ?)")
            values.append(match)
        }
        return (conditions, values)
    }

    private static let fillerWords: Set<String> = [
        "a", "an", "and", "at", "by", "from", "in", "my", "of", "on", "our", "the", "with",
        "image", "images", "photo", "photos", "picture", "pictures",
    ]

    /// Every meaningful word must match. Quoting makes user input safe as FTS5 syntax.
    static func matchExpression(_ search: String) -> String? {
        let words = search.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let meaningful = words.filter { !fillerWords.contains($0) }
        let used = meaningful.isEmpty ? words : meaningful
        return used.isEmpty ? nil : used.map { "\"\($0)\"" }.joined(separator: " ")
    }

    // MARK: Writing

    /// Makes the index match the library. Labels already worked out are kept.
    func replaceLibrary(with records: [PhotoRecord], albums: Set<String> = []) {
        struct Known { var created: Double; var keywords: String; var cell: String?; var screenshot: Bool }
        var known: [String: Known] = [:]
        let rows = query("SELECT id, created, keywords, cell, screenshot FROM photos") {
            (Self.text($0, 0) ?? "", Known(created: sqlite3_column_double($0, 1), keywords: Self.text($0, 2) ?? "",
                                           cell: Self.text($0, 3), screenshot: sqlite3_column_int($0, 4) != 0))
        }
        for (id, value) in rows { known[id] = value }

        let changed = records.filter { record in
            guard let old = known.removeValue(forKey: record.id) else { return true }
            return old.created != record.created?.timeIntervalSince1970 ?? 0 || old.keywords != record.keywords
                || old.cell != record.cell || old.screenshot != record.isScreenshot
        }
        inBatches(changed) { record in
            run("""
                INSERT INTO photos(id, shuffle, created, keywords, screenshot, cell) VALUES(?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET created = excluded.created, keywords = excluded.keywords,
                    screenshot = excluded.screenshot, cell = excluded.cell
                """, [record.id, Self.shuffleKey(record.id), record.created?.timeIntervalSince1970 ?? 0,
                      record.keywords, record.isScreenshot ? 1 : 0, record.cell])
            refreshSearch("p.id = ?", record.id)
        }
        inBatches(Array(known.keys)) { id in
            run("DELETE FROM search WHERE rowid = (SELECT n FROM photos WHERE id = ?)", [id])
            run("DELETE FROM photos WHERE id = ?", [id])
        }
        let oldAlbums = Set(albumNames())
        inBatches(Array(oldAlbums.subtracting(albums))) { run("DELETE FROM albums WHERE name = ?", [$0]) }
        inBatches(Array(albums.subtracting(oldAlbums))) { run("INSERT OR IGNORE INTO albums(name) VALUES(?)", [$0]) }
    }

    func setLabels(_ labels: [(id: String, labels: [String])]) {
        inBatches(labels) { item in
            run("UPDATE photos SET labels = ? WHERE id = ?", [item.labels.joined(separator: ","), item.id])
            refreshSearch("p.id = ?", item.id)
        }
    }

    /// The parts of `name` must be separated by ", ".
    func setPlace(_ name: String, cell: String) {
        inBatches([cell]) { cell in
            run("INSERT OR REPLACE INTO places(cell, name) VALUES(?, ?)", [cell, name])
            refreshSearch("p.cell = ?", cell)
        }
    }

    private func refreshSearch(_ condition: String, _ value: String) {
        run("""
            INSERT OR REPLACE INTO search(rowid, text)
            SELECT p.n, p.keywords || ' ' || coalesce(p.labels, '') || ' ' || coalesce(places.name, '')
            FROM photos p LEFT JOIN places ON places.cell = p.cell WHERE \(condition)
            """, [value])
    }

    /// Short transactions: iOS kills an app that is suspended while holding a lock on a shared database.
    private func inBatches<T>(_ items: [T], _ body: (T) -> Void) {
        for start in stride(from: 0, to: items.count, by: 200) {
            lock.lock()
            run("BEGIN IMMEDIATE")
            items[start..<min(start + 200, items.count)].forEach(body)
            run("COMMIT")
            lock.unlock()
        }
    }

    /// A fixed pseudo-random position per photo (FNV-1a, trimmed to fit a Double exactly).
    static func shuffleKey(_ id: String) -> Int {
        let hash = id.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return Int(hash >> 11)
    }

    // MARK: SQLite

    private func run(_ sql: String, _ values: [Any?] = []) {
        _ = query(sql, values) { _ in }
    }

    private func query<T>(_ sql: String, _ values: [Any?] = [], _ read: (OpaquePointer) -> T) -> [T] {
        lock.lock()
        defer { lock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            NSLog("Phwoto index: %@", String(cString: sqlite3_errmsg(db)))
            return []
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let value as String: sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case let value as Int: sqlite3_bind_int64(statement, index, Int64(value))
            case let value as Double: sqlite3_bind_double(statement, index, value)
            default: sqlite3_bind_null(statement, index)
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(read(statement))
            case SQLITE_DONE: return rows
            default:
                NSLog("Phwoto index: %@", String(cString: sqlite3_errmsg(db)))
                return rows
            }
        }
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(row, column).map { String(cString: $0) }
    }
}
