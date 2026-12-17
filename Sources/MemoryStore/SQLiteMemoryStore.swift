import ActionDSL
import Foundation
import SQLite3

public struct MemoryTask: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let title: String
    public let request: String
    public let state: String // active, queued, done, stopped
    public let outcome: String
    public let appBundleID: String
    public let createdAt: Double
    public let updatedAt: Double
}

public struct MemoryNote: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let content: String
    public let updatedAt: Double

    public init(path: String, content: String, updatedAt: Double) {
        self.path = path
        self.content = content
        self.updatedAt = updatedAt
    }
}

public struct EpisodicHistoryEntry: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let sessionID: String
    public let appName: String
    public let appBundleID: String
    public let goal: String
    public let steering: String
    public let actionsSummary: String
    public let outcome: String
    public let createdAt: Double
}

/// Local SQLite3 + FTS5 persistent learning & episodic memory store (mirrors Skydive's VFS + History archive).
/// Stores `preferences.md`, `memory.md`, `apps/<app>.md`, task records, and searchable cross-session history locally.
public final class SQLiteMemoryStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    public let databaseURL: URL

    public init(databaseURL: URL? = nil) throws {
        let url: URL
        if let databaseURL {
            url = databaseURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("Use", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appendingPathComponent("use.sqlite3")
        }
        self.databaseURL = url

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "SQLiteMemoryStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        try migrate()
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        lock.unlock()
    }

    private func migrate() throws {
        try exec("""
        PRAGMA journal_mode = WAL;
        PRAGMA busy_timeout = 3000;

        CREATE TABLE IF NOT EXISTS tasks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            request TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'active',
            outcome TEXT NOT NULL DEFAULT '',
            app_bundle_id TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS note_files (
            path TEXT PRIMARY KEY,
            content TEXT NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS note_files_fts USING fts5(
            path, content, tokenize='porter unicode61'
        );

        CREATE TABLE IF NOT EXISTS session_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            role TEXT NOT NULL,
            summary TEXT NOT NULL,
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS history_entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            app_name TEXT NOT NULL,
            app_bundle_id TEXT NOT NULL,
            goal TEXT NOT NULL,
            steering TEXT NOT NULL DEFAULT '',
            actions_summary TEXT NOT NULL DEFAULT '',
            outcome TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS history_fts USING fts5(
            entry_id UNINDEXED,
            app_name,
            goal,
            steering,
            actions_summary,
            outcome,
            tokenize='porter unicode61'
        );
        """)

        // Safe column upgrades for databases created before v2
        try? exec("ALTER TABLE tasks ADD COLUMN outcome TEXT NOT NULL DEFAULT '';")
        try? exec("ALTER TABLE tasks ADD COLUMN app_bundle_id TEXT NOT NULL DEFAULT '';")
    }

    // MARK: - VFS & History Action Execution

    public func execute(_ action: VFSAction) -> String {
        switch action {
        case .list:
            let notes = listAllNotes()
            if notes.isEmpty { return "(no memory files saved yet)" }
            return notes.map { "\($0.path) (\($0.content.count) chars)" }.joined(separator: "\n")

        case let .read(path, offset, limit):
            let clean = sanitizePath(path)
            guard let note = readNote(path: clean) else {
                return "Memory file not found: \(clean)"
            }
            let text = note.content
            if offset == nil, limit == nil {
                return text
            }
            let startIdx = max(0, min(text.count, offset ?? 0))
            let maxLen = max(1, limit ?? 2000)
            let s = text.index(text.startIndex, offsetBy: startIdx)
            let e = text.index(s, offsetBy: min(maxLen, text.count - startIdx))
            let slice = String(text[s..<e])
            if e < text.endIndex {
                return "\(slice)\n... [truncated; \(text.count - startIdx - slice.count) more chars from offset \(startIdx + slice.count)]"
            }
            return slice

        case let .write(path, content):
            let clean = sanitizePath(path)
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                deleteNote(path: clean)
                return "Cleared \(clean)."
            }
            writeNote(path: clean, content: trimmed)
            return "Saved \(clean) (\(trimmed.count) chars)."

        case let .append(path, content):
            let clean = sanitizePath(path)
            let addition = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !addition.isEmpty else { return "Nothing to append to \(clean)." }
            let existing = readNote(path: clean)?.content ?? ""
            let merged = mergeDeduplicatedLines(existing: existing, addition: addition)
            writeNote(path: clean, content: merged)
            return "Updated \(clean) (\(merged.count) chars total)."

        case let .patch(path, find, replace):
            let clean = sanitizePath(path)
            guard let note = readNote(path: clean) else {
                return "Cannot patch \(clean): file not found."
            }
            guard note.content.contains(find) else {
                return "Patch target not found in \(clean). Current preview: \(String(note.content.prefix(240)))"
            }
            let updated = note.content.replacingOccurrences(of: find, with: replace)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if updated.isEmpty {
                deleteNote(path: clean)
                return "Patched \(clean) (file now empty, removed)."
            }
            writeNote(path: clean, content: updated)
            return "Patched \(clean) (\(updated.count) chars)."

        case let .delete(path):
            let clean = sanitizePath(path)
            deleteNote(path: clean)
            return "Deleted \(clean)."

        case let .search(query):
            let hits = searchNotes(query: query)
            if hits.isEmpty { return "No memory notes matched \"\(query)\"." }
            return hits.map { "[\($0.path)]\n\(String($0.content.prefix(320)))" }.joined(separator: "\n\n")

        case let .memorize(fact, category):
            let cleanFact = fact.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanFact.isEmpty else { return "Nothing to memorize." }
            let targetPath = resolveMemorizePath(fact: cleanFact, category: category)
            let bullet = cleanFact.hasPrefix("- ") ? cleanFact : "- \(cleanFact)"
            let existing = readNote(path: targetPath)?.content ?? ""
            let merged = mergeDeduplicatedLines(existing: existing, addition: bullet)
            writeNote(path: targetPath, content: merged)
            return "Memorized into \(targetPath): \(bullet)"

        case let .historySearch(query):
            let hits = searchHistory(query: query, limit: 6)
            if hits.isEmpty { return "No past sessions matched \"\(query)\"." }
            return formatHistoryEntries(hits)

        case let .historyRecent(limit):
            let hits = recentHistory(limit: limit)
            if hits.isEmpty { return "(no past sessions recorded yet)" }
            return formatHistoryEntries(hits)
        }
    }

    // MARK: - Notes CRUD & FTS5 Search

    public func listNotePaths() -> [String] {
        listAllNotes().map(\.path)
    }

    public func listAllNotes() -> [MemoryNote] {
        lock.lock()
        defer { lock.unlock() }
        var out: [MemoryNote] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT path, content, updated_at FROM note_files ORDER BY updated_at DESC LIMIT 100;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let p = sqlite3_column_text(stmt, 0), let c = sqlite3_column_text(stmt, 1) {
                    out.append(MemoryNote(
                        path: String(cString: p),
                        content: String(cString: c),
                        updatedAt: sqlite3_column_double(stmt, 2)
                    ))
                }
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    public func readNote(path: String) -> MemoryNote? {
        let clean = sanitizePath(path)
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT path, content, updated_at FROM note_files WHERE path = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_bind_text(stmt, 1, clean, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let p = sqlite3_column_text(stmt, 0),
              let c = sqlite3_column_text(stmt, 1)
        else { return nil }
        return MemoryNote(path: String(cString: p), content: String(cString: c), updatedAt: sqlite3_column_double(stmt, 2))
    }

    public func writeNote(path: String, content: String) {
        let clean = sanitizePath(path)
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO note_files(path, content, updated_at) VALUES(?, ?, ?);", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, clean, -1, transient)
            sqlite3_bind_text(stmt, 2, content, -1, transient)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM note_files_fts WHERE path = ?;", -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delStmt, 1, clean, -1, transient)
            sqlite3_step(delStmt)
        }
        sqlite3_finalize(delStmt)

        var insStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT INTO note_files_fts(path, content) VALUES(?, ?);", -1, &insStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(insStmt, 1, clean, -1, transient)
            sqlite3_bind_text(insStmt, 2, content, -1, transient)
            sqlite3_step(insStmt)
        }
        sqlite3_finalize(insStmt)
    }

    public func deleteNote(path: String) {
        let clean = sanitizePath(path)
        lock.lock()
        defer { lock.unlock() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        var s1: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM note_files WHERE path = ?;", -1, &s1, nil) == SQLITE_OK {
            sqlite3_bind_text(s1, 1, clean, -1, transient)
            sqlite3_step(s1)
        }
        sqlite3_finalize(s1)

        var s2: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM note_files_fts WHERE path = ?;", -1, &s2, nil) == SQLITE_OK {
            sqlite3_bind_text(s2, 1, clean, -1, transient)
            sqlite3_step(s2)
        }
        sqlite3_finalize(s2)
    }

    public func searchNotes(query: String, limit: Int = 10) -> [MemoryNote] {
        let ftsQuery = buildSafeFTSQuery(query)
        lock.lock()
        defer { lock.unlock() }
        var out: [MemoryNote] = []
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        if !ftsQuery.isEmpty {
            var stmt: OpaquePointer?
            let sql = "SELECT path, content FROM note_files_fts WHERE note_files_fts MATCH ? ORDER BY rank LIMIT ?;"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, ftsQuery, -1, transient)
                sqlite3_bind_int(stmt, 2, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let p = sqlite3_column_text(stmt, 0), let c = sqlite3_column_text(stmt, 1) {
                        out.append(MemoryNote(path: String(cString: p), content: String(cString: c), updatedAt: 0))
                    }
                }
            }
            sqlite3_finalize(stmt)
        }

        // Fallback substring match for symbols/paths FTS5 tokenizers skip
        if out.isEmpty {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let pattern = "%\(trimmed)%"
                var stmt: OpaquePointer?
                let sql = "SELECT path, content, updated_at FROM note_files WHERE path LIKE ? OR content LIKE ? ORDER BY updated_at DESC LIMIT ?;"
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, pattern, -1, transient)
                    sqlite3_bind_text(stmt, 2, pattern, -1, transient)
                    sqlite3_bind_int(stmt, 3, Int32(limit))
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let p = sqlite3_column_text(stmt, 0), let c = sqlite3_column_text(stmt, 1) {
                            out.append(MemoryNote(path: String(cString: p), content: String(cString: c), updatedAt: sqlite3_column_double(stmt, 2)))
                        }
                    }
                }
                sqlite3_finalize(stmt)
            }
        }
        return out
    }

    // MARK: - Task Tracking & Cross-Session Episodic History Archive

    @discardableResult
    public func beginTask(title: String, request: String, appBundleID: String) -> Int64 {
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "INSERT INTO tasks(title, request, state, outcome, app_bundle_id, created_at, updated_at) VALUES(?, ?, 'active', '', ?, ?, ?);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, String(title.prefix(120)), -1, transient)
            sqlite3_bind_text(stmt, 2, request, -1, transient)
            sqlite3_bind_text(stmt, 3, appBundleID, -1, transient)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_bind_double(stmt, 5, now)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func finishTask(id: Int64, state: String, outcome: String) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE tasks SET state = ?, outcome = ?, updated_at = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, state, -1, transient)
            sqlite3_bind_text(stmt, 2, String(outcome.prefix(1000)), -1, transient)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_bind_int64(stmt, 4, id)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    public func recordHistoryEntry(
        sessionID: String,
        appName: String,
        appBundleID: String,
        goal: String,
        steering: [String],
        actionsSummary: [String],
        outcome: String
    ) {
        let now = Date().timeIntervalSince1970
        let steeringText = steering.joined(separator: " | ")
        let actionsText = actionsSummary.suffix(24).joined(separator: "; ")
        let trimmedOutcome = String(outcome.prefix(800))

        lock.lock()
        defer { lock.unlock() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "INSERT INTO history_entries(session_id, app_name, app_bundle_id, goal, steering, actions_summary, outcome, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionID, -1, transient)
            sqlite3_bind_text(stmt, 2, appName, -1, transient)
            sqlite3_bind_text(stmt, 3, appBundleID, -1, transient)
            sqlite3_bind_text(stmt, 4, goal, -1, transient)
            sqlite3_bind_text(stmt, 5, steeringText, -1, transient)
            sqlite3_bind_text(stmt, 6, actionsText, -1, transient)
            sqlite3_bind_text(stmt, 7, trimmedOutcome, -1, transient)
            sqlite3_bind_double(stmt, 8, now)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        let entryID = sqlite3_last_insert_rowid(db)
        var ftsStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "INSERT INTO history_fts(entry_id, app_name, goal, steering, actions_summary, outcome) VALUES(?, ?, ?, ?, ?, ?);",
            -1,
            &ftsStmt,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_int64(ftsStmt, 1, entryID)
            sqlite3_bind_text(ftsStmt, 2, appName, -1, transient)
            sqlite3_bind_text(ftsStmt, 3, goal, -1, transient)
            sqlite3_bind_text(ftsStmt, 4, steeringText, -1, transient)
            sqlite3_bind_text(ftsStmt, 5, actionsText, -1, transient)
            sqlite3_bind_text(ftsStmt, 6, trimmedOutcome, -1, transient)
            sqlite3_step(ftsStmt)
        }
        sqlite3_finalize(ftsStmt)

        // Retain last 250 episodic entries automatically
        var pruneStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM history_entries WHERE id NOT IN (SELECT id FROM history_entries ORDER BY created_at DESC LIMIT 250);",
            -1,
            &pruneStmt,
            nil
        ) == SQLITE_OK {
            sqlite3_step(pruneStmt)
        }
        sqlite3_finalize(pruneStmt)
    }

    public func searchHistory(query: String, limit: Int = 6) -> [EpisodicHistoryEntry] {
        let ftsQuery = buildSafeFTSQuery(query)
        lock.lock()
        defer { lock.unlock() }
        var ids: [Int64] = []
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        if !ftsQuery.isEmpty {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT entry_id FROM history_fts WHERE history_fts MATCH ? ORDER BY rank LIMIT ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, ftsQuery, -1, transient)
                sqlite3_bind_int(stmt, 2, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    ids.append(sqlite3_column_int64(stmt, 0))
                }
            }
            sqlite3_finalize(stmt)
        }

        if !ids.isEmpty {
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            var stmt: OpaquePointer?
            var out: [EpisodicHistoryEntry] = []
            let sql = "SELECT id, session_id, app_name, app_bundle_id, goal, steering, actions_summary, outcome, created_at FROM history_entries WHERE id IN (\(placeholders)) ORDER BY created_at DESC;"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                for (idx, id) in ids.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(idx + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(readHistoryRow(stmt))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }

        // Fallback LIKE search
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let pat = "%\(trimmed)%"
        var stmt: OpaquePointer?
        var out: [EpisodicHistoryEntry] = []
        let sql = """
        SELECT id, session_id, app_name, app_bundle_id, goal, steering, actions_summary, outcome, created_at
        FROM history_entries
        WHERE goal LIKE ? OR app_name LIKE ? OR steering LIKE ? OR outcome LIKE ?
        ORDER BY created_at DESC LIMIT ?;
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for i in 1...4 { sqlite3_bind_text(stmt, Int32(i), pat, -1, transient) }
            sqlite3_bind_int(stmt, 5, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(readHistoryRow(stmt))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    public func recentHistory(limit: Int = 8) -> [EpisodicHistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        var out: [EpisodicHistoryEntry] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, session_id, app_name, app_bundle_id, goal, steering, actions_summary, outcome, created_at FROM history_entries ORDER BY created_at DESC LIMIT ?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(readHistoryRow(stmt))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    public func historyCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM history_entries;", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW
        else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    public func recordSessionEvent(sessionID: String, role: String, summary: String) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT INTO session_events(session_id, role, summary, created_at) VALUES(?, ?, ?, ?);", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionID, -1, transient)
            sqlite3_bind_text(stmt, 2, role, -1, transient)
            sqlite3_bind_text(stmt, 3, summary, -1, transient)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - Smart Session Memory Preamble (Skydive-style Snapshot Injection)

    /// Builds a compact, high-signal context preamble for session start or context-window rollover:
    /// 1. `preferences.md` (user preferences & habits)
    /// 2. `memory.md` (persistent facts & workspace context)
    /// 3. `apps/<activeApp>.md` (learned UI quirks/shortcuts for the current app, if saved)
    /// 4. Top-2 FTS-recalled notes or past sessions relevant to the current goal
    /// 5. Compact index of remaining memory files
    public func buildMemoryPreamble(
        forApp appName: String? = nil,
        bundleID: String? = nil,
        goal: String? = nil
    ) -> String {
        var sections: [String] = []
        var includedPaths: Set<String> = []

        if let prefs = readNote(path: "preferences.md")?.content, !prefs.isEmpty {
            sections.append("### User Preferences (preferences.md)\n\(Self.clipAtLineBoundary(prefs, maxChars: 1200))")
            includedPaths.insert("preferences.md")
        }
        if let mem = readNote(path: "memory.md")?.content, !mem.isEmpty {
            sections.append("### Persistent Memory (memory.md)\n\(Self.clipAtLineBoundary(mem, maxChars: 1400))")
            includedPaths.insert("memory.md")
        }

        // Automatically surface learned app-specific playbook if present
        if let appPath = appNotePath(appName: appName, bundleID: bundleID),
           let appNote = readNote(path: appPath), !appNote.content.isEmpty
        {
            sections.append("### Learned App Notes (\(appPath))\n\(Self.clipAtLineBoundary(appNote.content, maxChars: 700))")
            includedPaths.insert(appPath)
        }

        // Automatically recall relevant extra notes & past episodes for this goal
        if let goal, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let noteHits = searchNotes(query: goal, limit: 4).filter { !includedPaths.contains($0.path) }.prefix(2)
            for hit in noteHits {
                sections.append("### Related Note (\(hit.path))\n\(Self.clipAtLineBoundary(hit.content, maxChars: 450))")
                includedPaths.insert(hit.path)
            }

            let historyHits = searchHistory(query: goal, limit: 2)
            if !historyHits.isEmpty {
                let compact = historyHits.map { h -> String in
                    var line = "- [\(h.appName)] Goal: \"\(Self.clipAtWordBoundary(h.goal, maxChars: 90))\" -> \(Self.clipAtWordBoundary(h.outcome, maxChars: 120))"
                    if !h.steering.isEmpty {
                        line += " (User feedback: \(Self.clipAtWordBoundary(h.steering, maxChars: 90)))"
                    }
                    return line
                }.joined(separator: "\n")
                sections.append("### Relevant Past Sessions\n\(compact)")
            }
        }

        let otherFiles = listNotePaths().filter { !includedPaths.contains($0) }
        if !otherFiles.isEmpty {
            sections.append("### Other Saved Memory Files (use `vfs_read` / `vfs_search`)\n" + otherFiles.prefix(16).joined(separator: ", "))
        }

        return sections.joined(separator: "\n\n")
    }

    /// Keeps complete lines up to `maxChars` so notes never end mid-word (`...before dec`).
    private static func clipAtLineBoundary(_ text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        var kept: [String] = []
        var total = 0
        for rawLine in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let cost = line.count + (kept.isEmpty ? 0 : 1)
            if total + cost > maxChars {
                if kept.isEmpty { return clipAtWordBoundary(line, maxChars: maxChars) }
                break
            }
            kept.append(line)
            total += cost
        }
        return kept.joined(separator: "\n")
    }

    private static func clipAtWordBoundary(_ text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        let prefix = String(trimmed.prefix(maxChars))
        if let space = prefix.lastIndex(where: \.isWhitespace), prefix.distance(from: prefix.startIndex, to: space) >= maxChars / 2 {
            return String(prefix[..<space]) + "…"
        }
        return prefix + "…"
    }

    public func appNotePath(appName: String?, bundleID: String?) -> String? {
        let raw = (appName?.isEmpty == false ? appName : bundleID) ?? ""
        let slug = raw.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !slug.isEmpty, slug != "unknown", slug != "use" else { return nil }
        return "apps/\(slug).md"
    }

    public func resetAllMemory() {
        try? exec("""
        DELETE FROM tasks;
        DELETE FROM note_files;
        DELETE FROM note_files_fts;
        DELETE FROM session_events;
        DELETE FROM history_entries;
        DELETE FROM history_fts;
        """)
    }

    // MARK: - Helpers

    private func readHistoryRow(_ stmt: OpaquePointer?) -> EpisodicHistoryEntry {
        func col(_ idx: Int32) -> String {
            sqlite3_column_text(stmt, idx).map { String(cString: $0) } ?? ""
        }
        return EpisodicHistoryEntry(
            id: sqlite3_column_int64(stmt, 0),
            sessionID: col(1),
            appName: col(2),
            appBundleID: col(3),
            goal: col(4),
            steering: col(5),
            actionsSummary: col(6),
            outcome: col(7),
            createdAt: sqlite3_column_double(stmt, 8)
        )
    }

    private func formatHistoryEntries(_ entries: [EpisodicHistoryEntry]) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return entries.map { e in
            let ts = fmt.string(from: Date(timeIntervalSince1970: e.createdAt))
            var parts = ["[\(ts) | \(e.appName)] Goal: \(e.goal)"]
            if !e.steering.isEmpty { parts.append("  User steered: \(e.steering)") }
            if !e.actionsSummary.isEmpty { parts.append("  Actions: \(String(e.actionsSummary.prefix(180)))") }
            if !e.outcome.isEmpty { parts.append("  Outcome: \(String(e.outcome.prefix(180)))") }
            return parts.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private func resolveMemorizePath(fact: String, category: String?) -> String {
        if let cat = category?.lowercased() {
            if cat == "preferences" || cat == "preferences.md" { return "preferences.md" }
            if cat == "memory" || cat == "memory.md" { return "memory.md" }
            if cat.hasPrefix("apps/") {
                let p = cat.hasSuffix(".md") ? cat : "\(cat).md"
                return sanitizePath(p)
            }
        }
        let lower = fact.lowercased()
        let prefKeywords = ["prefer", "always", "never", "default", "style", "shortcut", "likes ", "wants ", "avoid "]
        if prefKeywords.contains(where: { lower.contains($0) }) {
            return "preferences.md"
        }
        return "memory.md"
    }

    private func mergeDeduplicatedLines(existing: String, addition: String) -> String {
        var lines = existing.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let normalizedExisting = Set(lines.map { normalizeForDedup($0) })
        let newLines = addition.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        for line in newLines {
            let norm = normalizeForDedup(line)
            if !norm.isEmpty && !normalizedExisting.contains(norm) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    private func normalizeForDedup(_ line: String) -> String {
        line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-*•")))
            .lowercased()
    }

    private func buildSafeFTSQuery(_ raw: String) -> String {
        let stopWords: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "into", "your", "have", "what", "when", "where", "how", "can", "you", "please", "make", "open"]
        let words = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.lowercased() }
            .filter { $0.count >= 3 && !stopWords.contains($0) }
        var seen: Set<String> = []
        let unique = words.filter { seen.insert($0).inserted }.prefix(6)
        guard !unique.isEmpty else { return "" }
        return unique.map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    private func sanitizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "..", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "memory.md" : trimmed
    }

    private func exec(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "SQLite error \(rc)"
            sqlite3_free(errPtr)
            throw NSError(domain: "SQLiteMemoryStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }
}
