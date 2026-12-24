// SPDX-License-Identifier: GPL-3.0-or-later
//
// SQLite storage for the photo index. Vectors live in the `photos` table and are
// also kept in memory as one flat matrix for brute-force search. Text found on
// photos (OCR) goes to an FTS5 table for keyword search.

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum IndexDatabaseError: LocalizedError {
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .sqlite(let message): return "SQLite: \(message)"
        }
    }
}

struct PhotoRecord {
    let id: String
    let created: Date?
    let latitude: Double?
    let longitude: Double?
    let vector: [Float]
    let text: String
    /// Length of the text found by the quick pass; nil when `text` is from it.
    var coarseLength: Int? = nil
}

final class IndexDatabase {
    private var db: OpaquePointer?

    // In-memory mirror used for search.
    private(set) var ids: [String] = []
    private(set) var created: [Double] = []      // seconds since 1970, NaN when unknown
    private(set) var months: [UInt8] = []        // 1...12, 0 when unknown
    private(set) var latitudes: [Double] = []    // NaN when unknown
    private(set) var longitudes: [Double] = []
    private(set) var vectors: [Float] = []
    private(set) var dimension = 0
    private var rowOf: [String: Int] = [:]
    /// Classifier labels per photo id, strongest first.
    private(set) var labelsById: [String: [(String, Float)]] = [:]
    /// Photos that are mostly text (documents, passports, cards, screenshots of lists).
    /// CLIP sees them all as "a page with text", so they are shown only when their text matches.
    private(set) var textHeavyIds: Set<String> = []
    static let textHeavyLength = 60

    let model: String
    var count: Int { ids.count }
    var newestCreated: Date? {
        let valid = created.filter { !$0.isNaN }
        return valid.max().map { Date(timeIntervalSince1970: $0) }
    }

    /// `directory` is for tests; the app keeps the index in Application Support/Index.
    init(model: String, directory: URL? = nil) throws {
        self.model = model
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = directory ?? base.appendingPathComponent("Index", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("index.sqlite").path

        if sqlite3_open(path, &db) != SQLITE_OK {
            throw IndexDatabaseError.sqlite("open failed")
        }
        try exec("PRAGMA journal_mode=WAL")
        try exec("""
            CREATE TABLE IF NOT EXISTS photos(
                id TEXT PRIMARY KEY,
                created REAL,
                lat REAL,
                lon REAL,
                model TEXT NOT NULL,
                vector BLOB NOT NULL,
                ocr TEXT NOT NULL DEFAULT ''
            )
            """)
        try exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS photo_text USING fts5(
                id UNINDEXED, text, tokenize = 'unicode61 remove_diacritics 2'
            )
            """)
        // Added in build 18; each fails harmlessly when the column exists.
        // ocr_version: which text recognition pass a photo has had.
        // coarse_len: length of the large text only, the measure of "mostly text" photos.
        try? exec("ALTER TABLE photos ADD COLUMN ocr_version INTEGER NOT NULL DEFAULT 0")
        try? exec("ALTER TABLE photos ADD COLUMN coarse_len INTEGER")
        try? exec("ALTER TABLE photos ADD COLUMN kind TEXT")
        try exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        do {
            try migrate()
        } catch {
            // The index still works with the old text; the next launch tries again.
            try? exec("ROLLBACK")
            AppLog.shared.add("Обновление текста на фото не удалось: \(error.localizedDescription)")
        }
        // Scene labels from Apple's classifier; "" means "tried, nothing found".
        try exec("CREATE TABLE IF NOT EXISTS photo_labels(id TEXT PRIMARY KEY, labels TEXT NOT NULL)")
        try loadAll()
        loadLabels()
        loadTextHeavy()
        removeLegacyFiles(in: directory)
    }

    deinit {
        sqlite3_close(db)
    }

    func contains(_ id: String) -> Bool { rowOf[id] != nil }
    func row(of id: String) -> Int? { rowOf[id] }

    // MARK: - Writing

    func begin() { try? exec("BEGIN") }
    func commit() { try? exec("COMMIT") }

    func insert(_ record: PhotoRecord) throws {
        guard !contains(record.id) else { return }
        if dimension == 0 { dimension = record.vector.count }
        guard record.vector.count == dimension else { return }

        let sql = "INSERT OR REPLACE INTO photos(id, created, lat, lon, model, vector, ocr) VALUES(?,?,?,?,?,?,?)"
        try withStatement(sql) { stmt in
            sqlite3_bind_text(stmt, 1, record.id, -1, SQLITE_TRANSIENT)
            bindOptional(stmt, 2, record.created?.timeIntervalSince1970)
            bindOptional(stmt, 3, record.latitude)
            bindOptional(stmt, 4, record.longitude)
            sqlite3_bind_text(stmt, 5, model, -1, SQLITE_TRANSIENT)
            _ = record.vector.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 6, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
            }
            sqlite3_bind_text(stmt, 7, record.text, -1, SQLITE_TRANSIENT)
            try step(stmt)
        }
        try setText(record.text, coarseLength: record.coarseLength ?? record.text.count, for: record.id)
        appendInMemory(id: record.id, created: record.created?.timeIntervalSince1970,
                       lat: record.latitude, lon: record.longitude, vector: record.vector)
    }

    /// Removes photos that are gone from the library, on disk and in the in-memory mirror.
    func remove(ids toRemove: Set<String>) {
        let present = toRemove.filter { rowOf[$0] != nil }
        guard !present.isEmpty else { return }
        try? exec("SAVEPOINT remove_photos")
        for id in present {
            labelsById[id] = nil
            textHeavyIds.remove(id)
            resumeIds.remove(id)
            for sql in ["DELETE FROM photos WHERE id = ?", "DELETE FROM photo_text WHERE id = ?",
                        "DELETE FROM photo_labels WHERE id = ?"] {
                try? withStatement(sql) { stmt in
                    sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                    try step(stmt)
                }
            }
        }
        try? exec("RELEASE remove_photos")

        let oldIds = ids, oldCreated = created, oldLat = latitudes, oldLon = longitudes
        let oldVectors = vectors, dim = dimension
        ids = []; created = []; months = []; latitudes = []; longitudes = []; vectors = []; rowOf = [:]
        for row in oldIds.indices where !present.contains(oldIds[row]) {
            let seconds = oldCreated[row]
            appendInMemory(
                id: oldIds[row],
                created: seconds.isNaN ? nil : seconds,
                lat: oldLat[row].isNaN ? nil : oldLat[row],
                lon: oldLon[row].isNaN ? nil : oldLon[row],
                vector: Array(oldVectors[(row * dim)..<((row + 1) * dim)])
            )
        }
        if ids.isEmpty { dimension = 0 }
    }

    func reset() {
        try? exec("DELETE FROM photos")
        try? exec("DELETE FROM photo_text")
        try? exec("DELETE FROM photo_labels")
        labelsById = [:]
        textHeavyIds = []
        resumeIds = []
        ids = []; created = []; months = []; latitudes = []; longitudes = []
        vectors = []; dimension = 0; rowOf = [:]
    }

    // MARK: - Text on photos

    /// Current recognition pass: 2 = small text on photos of documents is read too.
    static let ocrVersion = 2
    /// Photos whose text reads like a CV.
    private(set) var resumeIds: Set<String> = []

    /// Rows whose text is recognized as this kind of document.
    func rows(of kind: DocumentKind) -> [Int] {
        switch kind {
        case .resume: return resumeIds.compactMap { rowOf[$0] }
        }
    }

    /// Stores the text of a photo that is already in `photos`, replacing what was there.
    func setText(_ text: String, coarseLength: Int, for id: String) throws {
        let kind = DocumentKind.detect(text)
        try withStatement("UPDATE photos SET ocr = ?, coarse_len = ?, kind = ?, ocr_version = ? WHERE id = ?") { stmt in
            sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(coarseLength))
            if let kind { sqlite3_bind_text(stmt, 3, kind.rawValue, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 3) }
            sqlite3_bind_int(stmt, 4, Int32(Self.ocrVersion))
            sqlite3_bind_text(stmt, 5, id, -1, SQLITE_TRANSIENT)
            try step(stmt)
        }
        try withStatement("DELETE FROM photo_text WHERE id = ?") { stmt in
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            try step(stmt)
        }
        if !text.isEmpty {
            try withStatement("INSERT INTO photo_text(id, text) VALUES(?, ?)") { stmt in
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, Self.foldYo(text), -1, SQLITE_TRANSIENT)
                try step(stmt)
            }
        }
        if coarseLength >= Self.textHeavyLength { textHeavyIds.insert(id) } else { textHeavyIds.remove(id) }
        if kind == .resume { resumeIds.insert(id) } else { resumeIds.remove(id) }
    }

    /// Photos read by an older pass, with the length of the text it found.
    func idsWithOldText() -> [(id: String, length: Int)] {
        var result: [(id: String, length: Int)] = []
        try? withStatement("SELECT id, length(ocr) FROM photos WHERE model = ? AND ocr_version < ? ORDER BY created DESC") { stmt in
            sqlite3_bind_text(stmt, 1, model, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(Self.ocrVersion))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { result.append((String(cString: c), Int(sqlite3_column_int(stmt, 1)))) }
            }
        }
        return result
    }

    /// Nothing more to read on these photos.
    func markTextCurrent(_ ids: [String]) {
        try? exec("SAVEPOINT text_current")
        for id in ids {
            try? withStatement("UPDATE photos SET ocr_version = ? WHERE id = ?") { stmt in
                sqlite3_bind_int(stmt, 1, Int32(Self.ocrVersion))
                sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT)
                try step(stmt)
            }
        }
        try? exec("RELEASE text_current")
    }

    /// FTS5 does not read "ё" as "е"; both the stored text and the query are folded.
    static func foldYo(_ text: String) -> String {
        text.replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "Ё", with: "Е")
    }

    /// Text recognized by older builds: "ё" folded once, CVs told from their text.
    private func migrate() throws {
        let version = "1.\(DocumentKind.version)"
        var current = ""
        try withStatement("SELECT value FROM meta WHERE key = 'text'") { stmt in
            if sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) { current = String(cString: c) }
        }
        guard current != version else { return }
        var resumes: [String] = []
        try withStatement("SELECT id, ocr FROM photos WHERE length(ocr) >= 60") { stmt in
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = sqlite3_column_text(stmt, 0), let text = sqlite3_column_text(stmt, 1) else { continue }
                if DocumentKind.detect(String(cString: text)) == .resume { resumes.append(String(cString: id)) }
            }
        }
        try exec("""
            BEGIN;
            DELETE FROM photo_text;
            INSERT INTO photo_text(id, text) SELECT id, replace(replace(ocr, 'ё', 'е'), 'Ё', 'Е') FROM photos WHERE ocr != '';
            UPDATE photos SET kind = NULL;
            """)
        for id in resumes {
            try withStatement("UPDATE photos SET kind = 'resume' WHERE id = ?") { stmt in
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                try step(stmt)
            }
        }
        try exec("INSERT OR REPLACE INTO meta(key, value) VALUES('text', '\(version)'); COMMIT;")
    }

    // MARK: - Labels

    func hasLabels(_ id: String) -> Bool { labelsById[id] != nil }

    /// Ids in the index that were never run through the classifier.
    var idsWithoutLabels: [String] { ids.filter { labelsById[$0] == nil } }

    func setLabels(_ labels: [(String, Float)], for id: String) {
        let encoded = labels.map { "\($0.0):\(String(format: "%.3f", $0.1))" }.joined(separator: ";")
        try? withStatement("INSERT OR REPLACE INTO photo_labels(id, labels) VALUES(?, ?)") { stmt in
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, encoded, -1, SQLITE_TRANSIENT)
            try step(stmt)
        }
        labelsById[id] = labels
    }

    private func loadTextHeavy() {
        try? withStatement("SELECT id FROM photos WHERE COALESCE(coarse_len, length(ocr)) >= ?") { stmt in
            sqlite3_bind_int(stmt, 1, Int32(Self.textHeavyLength))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { textHeavyIds.insert(String(cString: c)) }
            }
        }
        try? withStatement("SELECT id FROM photos WHERE kind = 'resume'") { stmt in
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { resumeIds.insert(String(cString: c)) }
            }
        }
    }

    func isTextHeavy(row: Int) -> Bool { row >= 0 && row < ids.count && textHeavyIds.contains(ids[row]) }

    private func loadLabels() {
        try? withStatement("SELECT id, labels FROM photo_labels") { stmt in
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let c = sqlite3_column_text(stmt, 0) else { continue }
                let id = String(cString: c)
                let raw = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                labelsById[id] = raw.split(separator: ";").compactMap { part in
                    let kv = part.split(separator: ":")
                    guard kv.count == 2, let v = Float(kv[1]) else { return nil }
                    return (String(kv[0]), v)
                }
            }
        }
    }

    func text(for id: String) -> String? {
        var result: String?
        try? withStatement("SELECT ocr FROM photos WHERE id = ?") { stmt in
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) {
                result = String(cString: c)
            }
        }
        return result
    }

    /// Row indexes whose OCR text matches any of the words, best match first.
    /// Words that say nothing about what is on a photo («моё резюме» is about «резюме»).
    static let textStopWords: Set<String> = [
        "мой", "моя", "моё", "мое", "мои", "моих", "моего", "мою", "для", "где", "как", "что", "это", "все", "всё",
        "найди", "найти", "покажи", "показать", "фото", "фотки", "фотографии", "фотография", "картинка", "снимок",
        "the", "and", "for", "with", "my", "find", "show", "photo", "photos", "picture", "image", "of", "in", "on", "a",
    ]

    /// Photos whose recognized text contains every meaningful query word (Russian endings
    /// ignored). All words must be there: one common word on a list of notes is not a match.
    func textMatches(words: [String], limit: Int = 300) -> [Int] {
        var seen: Set<String> = []
        let terms = words
            .map { $0.lowercased().replacingOccurrences(of: "ё", with: "е").filter { $0.isLetter || $0.isNumber } }
            .filter { $0.count >= 2 && !Self.textStopWords.contains($0) && seen.insert($0).inserted }
        guard !terms.isEmpty else { return [] }
        func pattern(_ term: String) -> String {
            let cyrillic = term.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
            if DocumentRelevance.indeclinable.contains(term) { return "\"\(term)\"" }
            if cyrillic && term.count >= 5 { return "\"\(PlaceIndex.stem(term))\"*" }
            if term.count >= 4 { return "\"\(term)\"*" }
            return "\"\(term)\""
        }
        // Each word may be found as any of its synonyms: «резюме» on a photo that says "CV".
        let match = terms.map { term -> String in
            let alts = QuerySynonyms.alternatives(for: term)
                .map { $0.replacingOccurrences(of: "ё", with: "е").filter { $0.isLetter || $0.isNumber } }
                .filter { $0.count >= 2 }
            return "(" + ([term] + alts).map(pattern).joined(separator: " OR ") + ")"
        }.joined(separator: " AND ")
        var rows: [Int] = []
        try? withStatement("SELECT id FROM photo_text WHERE photo_text MATCH ? ORDER BY rank LIMIT ?") { stmt in
            sqlite3_bind_text(stmt, 1, match, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0), let row = rowOf[String(cString: c)] {
                    rows.append(row)
                }
            }
        }
        return rows
    }

    // MARK: - Internals

    private func loadAll() throws {
        try withStatement("SELECT id, created, lat, lon, vector FROM photos WHERE model = ? ORDER BY rowid") { stmt in
            sqlite3_bind_text(stmt, 1, model, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idText = sqlite3_column_text(stmt, 0), let blob = sqlite3_column_blob(stmt, 4) else { continue }
                let bytes = Int(sqlite3_column_bytes(stmt, 4))
                let count = bytes / MemoryLayout<Float>.size
                let vector = Array(UnsafeBufferPointer(start: blob.assumingMemoryBound(to: Float.self), count: count))
                if dimension == 0 { dimension = count }
                guard count == dimension else { continue }
                appendInMemory(
                    id: String(cString: idText),
                    created: columnDouble(stmt, 1),
                    lat: columnDouble(stmt, 2),
                    lon: columnDouble(stmt, 3),
                    vector: vector
                )
            }
        }
    }

    private func appendInMemory(id: String, created seconds: Double?, lat: Double?, lon: Double?, vector: [Float]) {
        rowOf[id] = ids.count
        ids.append(id)
        created.append(seconds ?? .nan)
        if let seconds {
            months.append(UInt8(Calendar.current.component(.month, from: Date(timeIntervalSince1970: seconds))))
        } else {
            months.append(0)
        }
        latitudes.append(lat ?? .nan)
        longitudes.append(lon ?? .nan)
        vectors.append(contentsOf: vector)
    }

    private func columnDouble(_ stmt: OpaquePointer?, _ index: Int32) -> Double? {
        sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, index)
    }

    private func bindOptional(_ stmt: OpaquePointer?, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(error)
            throw IndexDatabaseError.sqlite(message)
        }
    }

    private func withStatement(_ sql: String, _ body: (OpaquePointer?) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw IndexDatabaseError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        try body(stmt)
    }

    private func step(_ stmt: OpaquePointer?) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw IndexDatabaseError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Phase 1 kept the index in flat files; it is rebuilt rather than migrated.
    private func removeLegacyFiles(in directory: URL) {
        for name in ["photo_ids.json", "photo_vectors.f32", "photo_meta.json"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
