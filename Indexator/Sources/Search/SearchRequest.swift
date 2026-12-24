// SPDX-License-Identifier: GPL-3.0-or-later
//
// Understands a typed or spoken query once, for every source. People speak in
// sentences: «найди моё последнее резюме, которое я отправлял в игровую компанию».
// Only «резюме» says what to look for; «последнее» is an order, «отправлял» points to
// sent mail, «игровую компанию» is a hint that lifts results but never hides them.

import Foundation

struct SearchRequest: Equatable {
    /// The query as the user gave it.
    let original: String
    /// Without commands, dates and order words; keeps prepositions, for the picture and meaning models.
    var text: String
    /// Words a result must have (with synonyms and endings, see DocumentRelevance).
    var words: [String]
    /// Words that only lift a result.
    var hints: [String]
    var dateFilter: DateFilter?
    /// «последнее», «свежие»: newest first.
    var newestFirst = false
    /// «которое я отправлял»: sent mail first.
    var wantsSent = false
    /// The query names a kind of document that can be told by its content.
    var kind: DocumentKind?

    /// Requests addressed to the app, not a description of the thing.
    private static let commands: Set<String> = [
        "найди", "найдите", "найти", "ищи", "поищи", "искать", "покажи", "покажите", "показать", "открой", "открыть", "дай", "дайте",
        "достань", "выведи", "хочу", "хочется", "нужно", "нужен", "нужна", "нужны", "надо", "можешь", "можно", "пожалуйста", "давай",
        "посмотреть", "увидеть", "вспомни", "помоги", "мне", "ну", "эй", "слушай", "привет",
        "find", "show", "search", "open", "please", "want", "need", "give", "get", "me", "i", "can", "you",
    ]
    /// Say nothing about the content; dropped from the required words only.
    private static let fillers: Set<String> = [
        "я", "у", "меня", "мой", "моя", "моё", "мое", "мои", "моего", "моей", "моих", "моим", "моими", "моём", "моем", "мою",
        "свой", "своя", "своё", "свое", "свои", "своего", "своей", "своих", "свою", "мы", "наш", "наша", "наше", "наши",
        "где", "лежит", "лежат", "лежало", "находится", "находятся", "есть", "был", "была", "было", "были", "куда", "когда", "какой",
        "какая", "какое", "какие", "который", "которая", "которое", "которые", "которую", "которого", "которой", "которых", "котором",
        "все", "всё", "всю", "весь", "это", "этот", "эта", "эту", "эти", "тот", "та", "те", "то", "там", "тут", "такой", "такое",
        "так", "как", "что", "чтобы", "или", "если", "ещё", "еще", "уже", "очень", "просто", "какой-то", "какую-то", "какое-то",
        "в", "во", "на", "с", "со", "к", "ко", "по", "за", "из", "от", "до", "об", "о", "обо", "про", "для", "при", "под", "над",
        "без", "и", "а", "но", "не", "же", "ли", "бы", "да",
        "the", "a", "an", "my", "mine", "our", "is", "are", "was", "were", "where", "which", "that", "this", "these", "those", "what",
        "how", "and", "or", "of", "in", "on", "at", "to", "for", "from", "with", "about", "by", "it", "as", "be", "do", "all", "we", "us",
    ]
    /// Name the container; dropped when the query says anything more specific.
    private static let containers: Set<String> = [
        "файл", "файлы", "файла", "файле", "файлов", "документ", "документы", "документа", "документе", "документов",
        "письмо", "письма", "письме", "письмом", "писем", "почта", "почту", "почте", "сообщение", "сообщения",
        "file", "files", "document", "documents", "doc", "docs", "email", "emails", "mail", "message", "messages",
    ]

    private static func isNewest(_ w: String) -> Bool {
        w.hasPrefix("последн") || w.hasPrefix("недавн") || w.hasPrefix("свеж") && w.count <= 7 || w.hasPrefix("новейш")
            || ["latest", "newest", "recent", "last"].contains(w)
    }
    private static func isSent(_ w: String) -> Bool {
        ["отправил", "отправлял", "отправлен", "послал", "посылал", "выслал", "высылал"].contains { w.hasPrefix($0) } || w == "sent"
    }
    /// Starts the part of a sentence that describes circumstances, not the thing.
    private static func isRelative(_ w: String) -> Bool { w.hasPrefix("котор") || w == "which" }

    static func parse(_ query: String, now: Date = Date(), calendar: Calendar = .current) -> SearchRequest {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let dated = QueryParser.parse(trimmed, now: now, calendar: calendar)
        var request = SearchRequest(original: trimmed, text: dated.text, words: [], hints: [], dateFilter: dated.dateFilter)

        // «свежий хлеб» is about bread, «свежее резюме» about the newest one: order words need company
        // from a kind of document, a container or media.
        let raw = dated.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let norm = raw.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        let hasKind = DocumentKind.inQuery(norm) != nil
        let hasContainer = norm.contains { containers.contains($0) || SearchEngineWords.isMedia($0) }

        var spoken: [String] = []        // for `text`
        var content: [(word: String, afterRelative: Bool)] = []
        var afterRelative = false
        for (i, word) in norm.enumerated() where !word.isEmpty {
            if isRelative(word) { afterRelative = true; spoken.append(raw[i]); continue }
            if commands.contains(word) { continue }
            if isNewest(word), !word.hasPrefix("свеж") || hasKind || hasContainer {
                request.newestFirst = true
                continue
            }
            if isSent(word) { request.wantsSent = true; spoken.append(raw[i]); continue }
            spoken.append(raw[i])
            if fillers.contains(word) { continue }
            // "QA-инженер" and "e-mail" are searched by their parts, the way texts are split.
            for part in word.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where !fillers.contains(String(part)) {
                content.append((String(part), afterRelative))
            }
        }
        request.text = spoken.joined(separator: " ")

        let specific = content.filter { !containers.contains($0.word) }
        if !specific.isEmpty { content = specific }

        let words = content.map(\.word)
        if let found = DocumentKind.inQuery(words) {
            request.kind = found.kind
            request.hints = words.indices.filter { !found.used.contains($0) }.map { words[$0] }
            request.words = [found.kind.names[0]]
        } else {
            let main = content.filter { !$0.afterRelative }.map(\.word)
            request.words = main.isEmpty ? words : main
            request.hints = main.isEmpty ? [] : content.filter(\.afterRelative).map(\.word)
        }

        // Nothing left («покажи фото», «где это»): keep what was said rather than search for nothing.
        if request.text.isEmpty && request.dateFilter == nil && !request.newestFirst { request.text = dated.text }
        return request
    }
}

/// Media words, kept apart from SearchEngine so the query parser has no UI or model dependencies.
enum SearchEngineWords {
    static let video: Set<String> = [
        "видео", "видос", "видосы", "видосик", "ролик", "ролики", "роликов", "ролика", "видеоролик", "видеоролики",
        "запись", "записи", "video", "videos", "clip", "clips", "movie", "movies",
    ]
    static let photo: Set<String> = [
        "фото", "фотки", "фотку", "фотографии", "фотография", "фотографию", "фоток", "снимки", "снимок", "снимков",
        "картинки", "картинка", "photo", "photos", "picture", "pictures", "pic", "pics",
    ]
    static func isMedia(_ word: String) -> Bool { video.contains(word) || photo.contains(word) }
}
