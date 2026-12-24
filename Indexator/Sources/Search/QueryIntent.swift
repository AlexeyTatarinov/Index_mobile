// SPDX-License-Identifier: GPL-3.0-or-later
//
// Guesses what kind of thing a query is after, so the results put the right
// section first: "моё резюме" wants documents, "письмо от банка" wants mail,
// "попугаи в парке" wants photos.

import Foundation

struct QueryIntent: Equatable {
    var wantsDocuments = false
    var wantsMail = false

    /// Word stems (lowercased) that point to files rather than pictures.
    static let documentStems = [
        "резюме", "resume", "договор", "контракт", "contract", "счёт", "счет", "invoice",
        "документ", "файл", "pdf", "docx", "word", "excel", "таблиц", "презентац", "отчёт", "отчет",
        "справк", "заявлен", "анкет", "инструкц", "руководств", "квитанц", "выписк", "налог",
        "декларац", "доверенност", "полис", "страховк", "диплом", "сертификат", "приказ",
        "протокол", "бланк", "статья", "книг", "конспект", "лекци", "курсов", "реферат",
        "заметк", "report", "document", "file", "agreement", "manual", "receipt",
    ]

    /// Too short to compare by beginning: «акт» is not «актёр».
    static let documentWords: Set<String> = ["акт", "акты", "акта", "смета", "смету", "сметы", "cv"]

    /// Word stems that point to email.
    static let mailStems = [
        "письм", "почт", "email", "mail", "gmail", "рассылк", "переписк",
        "уведомлени", "подтверждени", "бронировани", "booking", "билет", "заказ",
    ]

    static func detect(_ query: String) -> QueryIntent {
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let phrase = " " + words.joined(separator: " ") + " "
        var intent = QueryIntent()
        // By the beginning of a word: «факт» is not «акт», «сметана» is not «смета».
        intent.wantsDocuments = DocumentKind.inQuery(words) != nil || words.contains { word in
            documentWords.contains(word) || documentStems.contains { word.hasPrefix($0) }
        }
        intent.wantsMail = words.contains { word in mailStems.contains { word.hasPrefix($0) } }
            || [" ответ от ", " от банка ", " e mail "].contains { phrase.contains($0) }
        return intent
    }
}
