// SPDX-License-Identifier: GPL-3.0-or-later
//
// Keeps what was said before a pause. After a second or two of silence the on-device
// recognizer closes the phrase and starts the next one from an empty text, so
// «найди резюме … за прошлый год» used to end up as just «за прошлый год».

import Foundation

struct TranscriptAssembler {
    private var committed = ""
    private var current = ""
    private var phraseEnded = false

    var text: String { [committed, current].filter { !$0.isEmpty }.joined(separator: " ") }

    /// `endsPhrase`: the recognizer marked this result as the end of a phrase.
    mutating func update(_ partial: String, endsPhrase: Bool = false) {
        let partial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !partial.isEmpty else { return }
        if startsNewPhrase(partial) {
            committed = text
            current = ""
        }
        current = partial
        phraseEnded = endsPhrase
    }

    /// The recognizer rewrites the running phrase all the time; a new phrase is one that
    /// does not continue the old one after its end, or suddenly lost most of its words.
    private func startsNewPhrase(_ partial: String) -> Bool {
        let old = Self.words(current), new = Self.words(partial)
        guard let first = old.first else { return false }
        if phraseEnded { return !new.starts(with: old.prefix(3)) }
        return old.count >= 3 && new.count * 2 <= old.count && new.first != first
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}
