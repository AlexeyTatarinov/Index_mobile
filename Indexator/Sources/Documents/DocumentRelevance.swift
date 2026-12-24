// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pure helpers for document search precision and folder de-duplication.
// A document is shown when its text (or file name) contains most of the query's words;
// meaning-only matches are kept only when the model is very sure.

import Foundation

enum DocumentRelevance {
    /// Similarity at which a document is shown without any of the query's words, whatever the rest scores.
    static let semanticOnlyMinScore: Float = 0.86
    /// Meaning-only documents shown after the text matches, at most.
    static let semanticOnlyLimit = 3
    /// e5 scores are squeezed into 0.75–0.90, and a fixed threshold misses real matches. What tells
    /// a match is the distance from this query's typical (median) score: measured on 23 documents,
    /// unrelated text stays within +0.04, right answers start at about +0.055.
    static let semanticMargin: Float = 0.05
    static let semanticFloor: Float = 0.81
    /// With fewer documents than this the median says nothing.
    static let semanticMinSamples = 8

    /// The score a meaning-only result needs, given all scores of this query.
    static func semanticThreshold(scores: [Float]) -> Float {
        guard scores.count >= semanticMinSamples else { return semanticOnlyMinScore }
        let median = scores.sorted()[scores.count / 2]
        return min(semanticOnlyMinScore, max(semanticFloor, median + semanticMargin))
    }

    /// Lowercased, "ё" read as "е".
    static func fold(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
    }

    /// Query words as search stems: lowercased, stop words dropped, crude stemming.
    /// Two-letter words are kept ("CV", "ИП"), common short words are not.
    static func terms(_ query: String) -> [String] {
        termGroups(query, synonyms: false).compactMap(\.first)
    }

    /// Words of a text, folded, for prefix checks.
    static func words(_ text: String) -> Set<Substring> {
        Set(fold(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }))
    }

    /// Words of a file name or path, also with glued words taken apart:
    /// "MyResume.pdf" → my, resume; "AlexeyCV2024" → alexey, cv, 2024.
    static func nameWords(_ name: String) -> Set<Substring> {
        var spaced = ""
        let chars = Array(name.precomposedStringWithCanonicalMapping)
        for (i, c) in chars.enumerated() {
            if i > 0 {
                let p = chars[i - 1]
                let nextIsLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if (p.isLowercase && c.isUppercase) || (p.isUppercase && c.isUppercase && nextIsLower)
                    || (p.isLetter && c.isNumber) || (p.isNumber && c.isLetter) {
                    spaced.append(" ")
                }
            }
            spaced.append(c)
        }
        return words(name).union(words(spaced))
    }

    /// Query terms with their synonyms (QuerySynonyms): a group is found when any of
    /// its stems starts a word of the text, so «резюме» counts in a file named "CV".
    static func termGroups(_ query: String, synonyms: Bool = true) -> [[String]] {
        termGroups(words: query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init), synonyms: synonyms)
    }

    static func termGroups(words: [String], synonyms: Bool = true) -> [[String]] {
        var seen = Set<String>()
        return words
            .map(fold)
            .filter { $0.count >= 2 && !DocumentStore.stopWords.contains($0) }
            .compactMap { word -> [String]? in
                let term = DocumentStore.stem(word)
                guard seen.insert(term).inserted else { return nil }
                var group = [term]
                guard synonyms else { return group }
                for alt in QuerySynonyms.alternatives(for: word) {
                    let t = DocumentStore.stem(fold(QuerySynonyms.normalize(alt)))
                    if t.count >= 2, !group.contains(t) { group.append(t) }
                }
                return group
            }
    }

    /// Short Latin words must match whole (or as a plural): "vol" (flight) is not "volume".
    static func isWholeWord(_ stem: String) -> Bool {
        stem.count <= 3 && stem.unicodeScalars.allSatisfy { $0.isASCII && $0.properties.isAlphabetic }
            || indeclinable.contains(stem)
    }

    /// Matched whole: words without endings («резюме» is not «резюмируя») and forms whose
    /// stem starts unrelated words («плата» is not «платье»).
    static let indeclinable: Set<String> = ["резюме", "портфолио", "кофе", "метро", "такси", "пальто", "шоссе", "радио",
                                            "плата", "плату", "платы", "платой", "платеж"]

    private static func found(_ group: [String], in words: Set<Substring>) -> Bool {
        group.contains { stem in
            if isWholeWord(stem) { return words.contains(Substring(stem)) || words.contains(Substring(stem + "s")) }
            return words.contains { $0.hasPrefix(stem) }
        }
    }

    /// Fraction of terms that start some word of the text.
    static func coverage(terms: [String], in words: Set<Substring>) -> Double {
        coverage(groups: terms.map { [$0] }, in: words)
    }

    static func coverage(groups: [[String]], in words: Set<Substring>) -> Double {
        guard !groups.isEmpty else { return 0 }
        return Double(groups.filter { found($0, in: words) }.count) / Double(groups.count)
    }

    /// Whether enough of the query's words are in the text: all of them for up to
    /// four words, 80% for longer queries.
    static func isTextMatch(terms: [String], words: Set<Substring>) -> Bool {
        isTextMatch(groups: terms.map { [$0] }, words: words)
    }

    static func isTextMatch(groups: [[String]], words: Set<Substring>) -> Bool {
        guard !groups.isEmpty else { return false }
        // ceil(80%) in integers, so five words need exactly four.
        let needed = (groups.count * 4 + 4) / 5
        return groups.filter { found($0, in: words) }.count >= needed
    }

    /// FTS5 expression for one stem.
    static func ftsTerm(_ stem: String) -> String {
        isWholeWord(stem) ? "\"\(stem)\" OR \"\(stem)s\"" : "\"\(stem)\"*"
    }

    // MARK: - Folders

    /// Comparable path: symlinks resolved, "/private" prefix and trailing slash dropped.
    static func normalizedPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.resolvingSymlinksInPath().path
        if path.hasPrefix("/private/") { path.removeFirst("/private".count) }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// True when `path` is `folder` itself or lies anywhere inside it.
    static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
