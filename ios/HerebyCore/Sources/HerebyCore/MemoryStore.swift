import Foundation
import SQLite3

/// What this iPhone remembers of past meetings: the meetings the Mac filed, the reviews approved here, and an index of
/// the in-person recordings on this iPhone, all searchable in one SQLite FTS5 index. One file, `memory.sqlite`.
///
/// Every change is one transaction, so a crash leaves either the old state or the new one, never half a sync.
public actor MemoryStore {
    public enum Failure: Error, Equatable {
        case sqlite(String)
    }

    /// Closes the connection when the store goes away.
    private final class Connection: @unchecked Sendable {
        let raw: OpaquePointer
        init(_ raw: OpaquePointer) { self.raw = raw }
        deinit { sqlite3_close(raw) }
    }

    public let fileURL: URL
    private let connection: Connection
    private var db: OpaquePointer { connection.raw }

    private static let backfillAfter: TimeInterval = 25 * 86400
    private static let keyCursor = "drop_cursor"
    private static let keyLastSync = "last_drop_sync_at"
    private static let keyFeed = "feed_json"
    private static let keyNeedsBackfill = "needs_backfill"

    public init(directory: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("memory.sqlite")
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        var handle: OpaquePointer?
        guard sqlite3_open_v2(fileURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw Failure.sqlite(message)
        }
        do {
            try Self.prepareSchema(handle)
        } catch {
            sqlite3_close(handle)
            throw error
        }
        connection = Connection(handle)
        #if os(iOS)
        try? files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                 ofItemAtPath: fileURL.path)
        #endif
    }

    private static func prepareSchema(_ db: OpaquePointer) throws {
        sqlite3_busy_timeout(db, 5000)
        for statement in [
            "PRAGMA journal_mode = WAL",
            "PRAGMA synchronous = NORMAL",
            "CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            """
            CREATE TABLE IF NOT EXISTS meetings (ref TEXT PRIMARY KEY, start_ts REAL NOT NULL, title TEXT NOT NULL,
                json TEXT NOT NULL, review_id TEXT, phone_id TEXT, sid TEXT, drop_id TEXT)
            """,
            "CREATE INDEX IF NOT EXISTS meetings_start ON meetings (start_ts DESC)",
            "CREATE INDEX IF NOT EXISTS meetings_drop ON meetings (drop_id)",
            """
            CREATE TABLE IF NOT EXISTS archived_reviews (id TEXT PRIMARY KEY, approved_ts REAL NOT NULL,
                title TEXT NOT NULL, json TEXT NOT NULL)
            """,
            """
            CREATE TABLE IF NOT EXISTS recordings_index (id TEXT PRIMARY KEY, started_ts REAL NOT NULL,
                title TEXT NOT NULL, body TEXT NOT NULL)
            """,
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(kind UNINDEXED, item_id UNINDEXED, title, people,
                body, tokenize='unicode61')
            """,
        ] {
            try exec(db, statement)
        }
    }

    // MARK: Sync state

    /// The highest drop seq this iPhone has applied.
    public func cursor() -> Int64 { value(Self.keyCursor).flatMap { Int64($0) } ?? 0 }

    public func lastDropSyncAt() -> Date? { value(Self.keyLastSync).flatMap { Timestamp.date($0) } }

    /// The Mac's newest Up next feed.
    public func cachedFeed() -> Feed? {
        guard let json = value(Self.keyFeed) else { return nil }
        return try? Self.decode(Feed.self, json)
    }

    /// Whether to ask the Mac to drop everything again: before this iPhone has ever synced (a fresh pairing), when the
    /// last sync is so old that drops may have expired on the relay unseen, or when an earlier request failed.
    public func needsBackfill(now: Date) -> Bool {
        if value(Self.keyNeedsBackfill) == "1" { return true }
        guard let last = lastDropSyncAt() else { return true }
        return now.timeIntervalSince(last) > Self.backfillAfter
    }

    /// Records whether a backfill request is still owed.
    public func setNeedsBackfill(_ needed: Bool) {
        try? write { try self.setValue(Self.keyNeedsBackfill, needed ? "1" : nil) }
    }

    // MARK: Drops

    /// Applies drops in order, in one transaction, then moves the cursor past `maxSeq` and every applied seq (never back), and records the sync time.
    public func apply(drops: [OpenedDrop], maxSeq: Int64, now: Date) throws {
        try write {
            for drop in drops {
                switch drop.payload {
                case .feed(let feed):
                    try self.setValue(Self.keyFeed, try Self.encode(feed))
                case .meeting(let meeting):
                    try self.upsert(meeting, dropId: drop.id)
                case .gone(let ref):
                    try self.removeMeeting(ref: ref, dropId: drop.id)
                }
            }
            try self.setValue(Self.keyCursor, String(max(self.cursor(), maxSeq, drops.map(\.seq).max() ?? 0)))
            try self.setValue(Self.keyLastSync, Timestamp.utc(now))
        }
    }

    private func upsert(_ meeting: MeetingMemory, dropId: String) throws {
        var stored = meeting
        stored.archivedReview = nil
        let json = try Self.encode(stored)
        let held = try rows("SELECT ref, json, drop_id FROM meetings WHERE ref = ? OR drop_id = ?", [meeting.ref, dropId]) {
            (ref: $0.text(0), json: $0.text(1), dropId: $0.text(2))
        }
        // When the Mac sends everything again, most of it is already here.
        if held.count == 1, held[0].ref == meeting.ref, held[0].dropId == dropId, held[0].json == json { return }
        // Removing a row from the search index reads all of it, so a meeting that is new here skips that.
        if !held.isEmpty {
            // A meeting moved to a new key on the Mac replaces the one this drop id held before.
            try run("DELETE FROM memory_fts WHERE kind = 'meeting' AND item_id IN (SELECT ref FROM meetings WHERE ref = ? OR drop_id = ?)",
                    [meeting.ref, dropId])
            try run("DELETE FROM meetings WHERE drop_id = ? AND ref != ?", [dropId, meeting.ref])
        }
        try run("""
            INSERT INTO meetings (ref, start_ts, title, json, review_id, phone_id, sid, drop_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(ref) DO UPDATE SET start_ts = excluded.start_ts, title = excluded.title, json = excluded.json,
                review_id = excluded.review_id, phone_id = excluded.phone_id, sid = excluded.sid, drop_id = excluded.drop_id
            """, [meeting.ref, meeting.start.timeIntervalSince1970, meeting.title, json, meeting.reviewId,
                  meeting.phoneId, meeting.sid, dropId])
        try addToIndex(.meeting, id: meeting.ref, title: meeting.title, people: meeting.people, body: Self.body(of: meeting))
    }

    private func removeMeeting(ref: String, dropId: String) throws {
        try run("DELETE FROM memory_fts WHERE kind = 'meeting' AND item_id IN (SELECT ref FROM meetings WHERE ref = ? OR drop_id = ?)",
                [ref, dropId])
        try run("DELETE FROM meetings WHERE ref = ? OR drop_id = ?", [ref, dropId])
    }

    // MARK: Reviews approved here

    public func archive(_ archived: ArchivedReview) throws {
        try write {
            try self.run("INSERT OR REPLACE INTO archived_reviews (id, approved_ts, title, json) VALUES (?, ?, ?, ?)",
                         [archived.id, archived.approvedAt.timeIntervalSince1970, archived.meeting.title,
                          try Self.encode(archived)])
            try self.reindex(.review, id: archived.id, title: archived.meeting.title, people: archived.meeting.people,
                             body: Self.body(of: archived))
        }
    }

    /// Newest approval first.
    public func archivedReviews() -> [ArchivedReview] {
        (try? rows("SELECT json FROM archived_reviews ORDER BY approved_ts DESC", []) { try Self.decode(ArchivedReview.self, $0.text(0)) })
            ?? []
    }

    public func archivedReview(id: String) -> ArchivedReview? {
        try? rows("SELECT json FROM archived_reviews WHERE id = ?", [id]) { try Self.decode(ArchivedReview.self, $0.text(0)) }.first
    }

    // MARK: Recordings on this iPhone

    public func index(recording: LocalRecording) throws {
        try write { try self.indexRecording(recording) }
    }

    /// Makes the index hold exactly these recordings. One that is already in it unchanged is left alone.
    public func syncRecordings(_ recordings: [LocalRecording]) throws {
        try write {
            let keep = Set(recordings.map(\.id))
            let indexed = try self.rows("SELECT id, started_ts, title, body FROM recordings_index", []) {
                (id: $0.text(0), startedAt: $0.double(1), title: $0.text(2), body: $0.text(3))
            }
            for stale in indexed where !keep.contains(stale.id) { try self.dropRecording(stale.id) }
            let known = Dictionary(uniqueKeysWithValues: indexed.map { ($0.id, $0) })
            for recording in recordings {
                if let same = known[recording.id], same.startedAt == recording.startedAt.timeIntervalSince1970,
                   same.title == recording.title, same.body == Self.body(of: recording) { continue }
                try self.indexRecording(recording)
            }
        }
    }

    public func removeRecording(id: String) throws {
        try write { try self.dropRecording(id) }
    }

    private func indexRecording(_ recording: LocalRecording) throws {
        let body = Self.body(of: recording)
        try run("INSERT OR REPLACE INTO recordings_index (id, started_ts, title, body) VALUES (?, ?, ?, ?)",
                [recording.id, recording.startedAt.timeIntervalSince1970, recording.title, body])
        try reindex(.recording, id: recording.id, title: recording.title, people: [], body: body)
    }

    private func dropRecording(_ id: String) throws {
        try run("DELETE FROM recordings_index WHERE id = ?", [id])
        try run("DELETE FROM memory_fts WHERE kind = 'recording' AND item_id = ?", [id])
    }

    // MARK: Reading

    /// Newest first, each with the review approved here for it, when there is one.
    public func recentMeetings(limit: Int = 50) -> [MeetingMemory] {
        let meetings = (try? rows("SELECT json FROM meetings ORDER BY start_ts DESC LIMIT ?", [Int64(limit)]) {
            try Self.decode(MeetingMemory.self, $0.text(0))
        }) ?? []
        return meetings.map(linked)
    }

    public func meeting(ref: String) -> MeetingMemory? {
        (try? rows("SELECT json FROM meetings WHERE ref = ?", [ref]) { try Self.decode(MeetingMemory.self, $0.text(0)) })?
            .first.map(linked)
    }

    /// Everything remembered, newest first, for one list: filed meetings, approved reviews no filed meeting covers yet,
    /// and recordings on this iPhone.
    public func recentItems(limit: Int = 50) -> [MemoryItem] {
        let sql = """
            SELECT 'meeting', ref, title, start_ts FROM meetings
            UNION ALL
            SELECT 'review', id, title, approved_ts FROM archived_reviews
                WHERE id NOT IN (SELECT review_id FROM meetings WHERE review_id IS NOT NULL)
            UNION ALL
            SELECT 'recording', id, title, started_ts FROM recordings_index
            ORDER BY 4 DESC LIMIT ?
            """
        // The search index has no lookup by item, so its people are read once for the whole list, not once per row.
        let indexed = (try? rows("SELECT kind, item_id, people FROM memory_fts", []) { ($0.text(0) + ":" + $0.text(1), $0.text(2)) }) ?? []
        let people = Dictionary(indexed, uniquingKeysWith: { first, _ in first })
        return (try? rows(sql, [Int64(limit)]) { row in
            MemoryItem(kind: MemoryItem.Kind(rawValue: row.text(0)) ?? .meeting, itemId: row.text(1), title: row.text(2),
                       date: Date(timeIntervalSince1970: row.double(3)),
                       people: Self.splitPeople(people[row.text(0) + ":" + row.text(1)] ?? ""))
        }) ?? []
    }

    private func linked(_ meeting: MeetingMemory) -> MeetingMemory {
        var meeting = meeting
        if let reviewId = meeting.reviewId { meeting.archivedReview = archivedReview(id: reviewId) }
        return meeting
    }

    // MARK: Search

    /// Best matches first. Every word typed must appear; the last may be the start of a word, so results come as the
    /// person types. Punctuation is ignored, so no query is ever an FTS syntax error.
    public func search(_ query: String, limit: Int = 20) -> [MemoryHit] {
        guard let match = Self.ftsQuery(query) else { return [] }
        return runSearch(match, limit: limit)
    }

    /// Best matches for a natural-language question, dropping filler words and matching any content word so BM25 ranks
    /// meetings covering the most terms highest.
    public func searchQuestion(_ question: String, limit: Int = 20) -> [MemoryHit] {
        guard let match = Self.questionFtsQuery(question) else { return [] }
        return runSearch(match, limit: limit)
    }

    private func runSearch(_ match: String, limit: Int) -> [MemoryHit] {
        let open = "\u{2}", close = "\u{3}"
        let sql = """
            SELECT f.kind, f.item_id, f.title, f.people,
                   snippet(memory_fts, -1, '\(open)', '\(close)', '…', 14),
                   bm25(memory_fts, 0.0, 0.0, 6.0, 3.0, 1.0) AS score,
                   COALESCE(m.start_ts, a.approved_ts, r.started_ts, 0)
            FROM memory_fts f
            LEFT JOIN meetings m ON f.kind = 'meeting' AND m.ref = f.item_id
            LEFT JOIN archived_reviews a ON f.kind = 'review' AND a.id = f.item_id
            LEFT JOIN recordings_index r ON f.kind = 'recording' AND r.id = f.item_id
            WHERE memory_fts MATCH ?
            ORDER BY score, 7 DESC
            LIMIT ?
            """
        return (try? rows(sql, [match, Int64(max(1, limit))]) { row in
            let item = MemoryItem(kind: MemoryItem.Kind(rawValue: row.text(0)) ?? .meeting, itemId: row.text(1),
                                  title: row.text(2), date: Date(timeIntervalSince1970: row.double(6)),
                                  people: Self.splitPeople(row.text(3)))
            return MemoryHit(item: item, parts: Self.parts(row.text(4), open: open, close: close), rank: row.double(5))
        }) ?? []
    }

    private static let stopWords: Set<String> = [
        "a", "about", "an", "and", "are", "as", "ask", "asked", "at", "be", "been", "by", "can", "could", "did", "do",
        "does", "for", "from", "had", "has", "have", "he", "her", "his", "how", "i", "in", "is", "it", "its", "me",
        "my", "of", "on", "or", "our", "said", "say", "she", "should", "so", "tell", "that", "the", "their", "them",
        "there", "these", "they", "this", "those", "to", "told", "us", "was", "we", "were", "what", "when", "where",
        "which", "who", "why", "will", "with", "would", "you", "your",
    ]

    /// Splits by Unicode scalar (not grapheme cluster), so Prepend characters cannot swallow a quote or a letter.
    static func tokens(_ query: String) -> [String] {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in query.precomposedStringWithCanonicalMapping.unicodeScalars {
            let cat = scalar.properties.generalCategory
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                current.append(scalar)
            } else if !current.isEmpty && (cat == .nonspacingMark || cat == .spacingMark) {
                current.append(scalar)
            } else if !current.isEmpty {
                words.append(String(current))
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words
    }

    /// Each word becomes a quoted FTS5 prefix string, so `C++`, `O'Brien`, `25%`, `"` and Unicode Prepend characters are all safe.
    static func ftsQuery(_ query: String) -> String? {
        let words = tokens(query)
        guard !words.isEmpty else { return nil }
        return words.prefix(16).map { "\"\($0)\"*" }.joined(separator: " ")
    }

    static func questionFtsQuery(_ question: String) -> String? {
        let words = tokens(question)
        guard !words.isEmpty else { return nil }
        let content = words.filter { !stopWords.contains($0.lowercased()) }
        let chosen = content.isEmpty ? words : content
        return chosen.prefix(16).map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    static func parts(_ snippet: String, open: String, close: String) -> [MemoryHit.Part] {
        var parts: [MemoryHit.Part] = []
        var rest = Substring(snippet)
        while let start = rest.range(of: open) {
            if start.lowerBound > rest.startIndex {
                parts.append(.init(text: String(rest[rest.startIndex..<start.lowerBound]), isMatch: false))
            }
            rest = rest[start.upperBound...]
            let end = rest.range(of: close)
            parts.append(.init(text: String(rest[rest.startIndex..<(end?.lowerBound ?? rest.endIndex)]), isMatch: true))
            rest = end.map { rest[$0.upperBound...] } ?? rest[rest.endIndex...]
        }
        if !rest.isEmpty { parts.append(.init(text: String(rest), isMatch: false)) }
        return parts.filter { !$0.text.isEmpty }
    }

    // MARK: Unpair

    /// Forgets everything the pairing brought: filed meetings, the feed, the cursor and approved reviews. The index of
    /// recordings on this iPhone stays, because the recordings do.
    public func wipeAll() throws {
        try write {
            try self.run("DELETE FROM meetings", [])
            try self.run("DELETE FROM archived_reviews", [])
            try self.run("DELETE FROM kv", [])
            try self.run("DELETE FROM memory_fts WHERE kind != 'recording'", [])
        }
    }

    // MARK: Index text

    private func reindex(_ kind: MemoryItem.Kind, id: String, title: String, people: [String], body: String) throws {
        try run("DELETE FROM memory_fts WHERE kind = ? AND item_id = ?", [kind.rawValue, id])
        try addToIndex(kind, id: id, title: title, people: people, body: body)
    }

    private func addToIndex(_ kind: MemoryItem.Kind, id: String, title: String, people: [String], body: String) throws {
        try run("INSERT INTO memory_fts (kind, item_id, title, people, body) VALUES (?, ?, ?, ?, ?)",
                [kind.rawValue, id, title, people.joined(separator: "\n"), body])
    }

    private static func splitPeople(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    static func body(of meeting: MeetingMemory) -> String {
        (meeting.summary + meeting.decisions + meeting.tasks.map(\.title) + meeting.moments.map(\.text)
            + meeting.transcript.map(\.text)).joined(separator: "\n")
    }

    static func body(of review: ArchivedReview) -> String {
        var lines = [review.meeting.summary]
        lines += review.kept.flatMap { [$0.title, $0.note] }
        for question in review.questions {
            lines.append(question.text)
            if let answer = review.answers[question.id] { lines.append(answer) }
        }
        lines.append(review.notes)
        if let project = review.meeting.project { lines.append(project) }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func body(of recording: LocalRecording) -> String {
        ([recording.notes] + recording.marks.map(\.note) + recording.lines.map(\.text)).filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // MARK: SQLite

    private func value(_ key: String) -> String? {
        (try? rows("SELECT value FROM kv WHERE key = ?", [key]) { $0.text(0) })?.first
    }

    private func setValue(_ key: String, _ value: String?) throws {
        if let value {
            try run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [key, value])
        } else {
            try run("DELETE FROM kv WHERE key = ?", [key])
        }
    }

    private func write(_ body: () throws -> Void) throws {
        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            try body()
            try Self.exec(db, "COMMIT")
        } catch {
            try? Self.exec(db, "ROLLBACK")
            throw error
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(message)
            throw Failure.sqlite(text)
        }
    }

    private func run(_ sql: String, _ values: [(any Sendable)?]) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else { throw Failure.sqlite(String(cString: sqlite3_errmsg(db))) }
    }

    private func rows<T>(_ sql: String, _ values: [(any Sendable)?], _ read: (Row) throws -> T) throws -> [T] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var found: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw Failure.sqlite(String(cString: sqlite3_errmsg(db))) }
            // A row that no longer decodes, say from an older app, is left out rather than hiding the rest.
            if let value = try? read(Row(statement: statement)) { found.append(value) }
        }
        return found
    }

    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func prepare(_ sql: String, _ values: [(any Sendable)?]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Failure.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            guard let value else {
                sqlite3_bind_null(statement, index)
                continue
            }
            switch value {
            case let text as String: sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case let number as Double: sqlite3_bind_double(statement, index, number)
            case let number as Int64: sqlite3_bind_int64(statement, index, number)
            case let number as Int: sqlite3_bind_int64(statement, index, Int64(number))
            default:
                sqlite3_finalize(statement)
                throw Failure.sqlite("cannot bind \(String(describing: value))")
            }
        }
        return statement
    }

    private struct Row {
        let statement: OpaquePointer

        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }

        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}
