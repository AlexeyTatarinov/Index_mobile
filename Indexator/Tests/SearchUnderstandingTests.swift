// SPDX-License-Identifier: GPL-3.0-or-later
//
// How spoken and typed queries are understood, and how documents are told apart.

import XCTest
@testable import Indexator

final class SearchRequestTests: XCTestCase {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        c.firstWeekday = 2
        return c
    }()
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d))! }
    private func parse(_ q: String) -> SearchRequest { SearchRequest.parse(q, now: date(2026, 12, 24), calendar: calendar) }

    func testLongSpokenResumeQuery() {
        let r = parse("найди моё последнее резюме, которое я отправлял в игровую компанию")
        XCTAssertEqual(r.kind, .resume)
        XCTAssertEqual(r.words, ["резюме"])
        XCTAssertTrue(r.newestFirst)
        XCTAssertTrue(r.wantsSent)
        XCTAssertEqual(r.hints, ["игровую", "компанию"])
        XCTAssertNil(r.dateFilter)
    }

    func testResumeByOtherNames() {
        for q in ["cv", "CV", "моё CV", "покажи мне резюме", "файл с моим опытом работы", "curriculum vitae", "my resume"] {
            let r = parse(q)
            XCTAssertEqual(r.kind, .resume, q)
            XCTAssertEqual(r.words, ["резюме"], q)
        }
        XCTAssertNil(parse("договор аренды").kind)
    }

    func testCommandsAndFillersLeaveTheQuery() {
        let r = parse("покажи пожалуйста фото собаки на пляже")
        XCTAssertEqual(r.text, "фото собаки на пляже")
        XCTAssertEqual(r.words.filter { !SearchEngineWords.isMedia($0) }, ["собаки", "пляже"])
        XCTAssertEqual(parse("где лежит договор на квартиру").words, ["договор", "квартиру"])
        XCTAssertEqual(parse("документ про страховку").words, ["страховку"])
    }

    func testRelativeClauseOnlyHints() {
        let r = parse("договор, который я подписывал с банком")
        XCTAssertEqual(r.words, ["договор"])
        XCTAssertTrue(r.hints.contains("банком"))
    }

    func testOrderWordsNeedCompany() {
        XCTAssertTrue(parse("последние фото").newestFirst)
        XCTAssertFalse(parse("свежий хлеб").newestFirst)
        XCTAssertEqual(parse("свежий хлеб").words, ["свежий", "хлеб"])
        XCTAssertTrue(parse("свежее резюме").newestFirst)
    }

    func testDatePhrases() {
        XCTAssertEqual(parse("договор за прошлый год").dateFilter?.from, date(2025, 1, 1))
        XCTAssertEqual(parse("договор за прошлый год").words, ["договор"])
        XCTAssertEqual(parse("письма за прошлую неделю").dateFilter?.from, date(2026, 12, 14))
        XCTAssertEqual(parse("письма за прошлую неделю").dateFilter?.to, date(2026, 12, 21))
        XCTAssertEqual(parse("фото прошлым летом").dateFilter?.from, date(2026, 6, 1))
        XCTAssertNotNil(parse("фото за последние три месяца").dateFilter)
        XCTAssertNotNil(parse("чеки за последний месяц").dateFilter)
        XCTAssertNotNil(parse("photos from last week").dateFilter)
    }

    func testMonthsAreWholeWords() {
        for q in ["маяк", "майка", "мартышка", "зимородок"] {
            XCTAssertNil(parse(q).dateFilter, q)
            XCTAssertEqual(parse(q).words, [q])
        }
        XCTAssertEqual(parse("море в мае").dateFilter?.months, [5])
    }

    func testIntentUsesWholeWords() {
        XCTAssertTrue(QueryIntent.detect("моё резюме").wantsDocuments)
        XCTAssertTrue(QueryIntent.detect("опыт работы").wantsDocuments)
        XCTAssertTrue(QueryIntent.detect("акт приёма").wantsDocuments)
        XCTAssertFalse(QueryIntent.detect("факт").wantsDocuments)
        XCTAssertFalse(QueryIntent.detect("сметана").wantsDocuments)
        XCTAssertTrue(QueryIntent.detect("ответ от банка").wantsMail)
    }
}

final class DocumentKindTests: XCTestCase {
    static let hiddenCV = """
    Алексей Иванов
    Валенсия, Испания, alexey@example.com, +34 600 000 000

    Опыт работы
    2021 – по настоящее время: тестировщик, игровая студия
    Образование
    Технический университет, 2017
    Навыки
    Python, SQL, Jira
    """

    func testCVWithoutTheWord() {
        XCTAssertEqual(DocumentKind.detect(Self.hiddenCV), .resume)
        XCTAssertEqual(DocumentKind.detect("""
        Jane Doe
        jane@example.com
        Experience
        QA Lead, 2019 - Present
        Education
        BSc, 2015
        Skills
        Unity, VR testing
        """), .resume)
        XCTAssertEqual(DocumentKind.detect("""
        Curriculum Vitae
        Experiencia laboral
        2019 - 2024 probador de juegos
        Formación académica
        Universidad de Valencia
        Idiomas
        Español, inglés
        """), .resume)
    }

    func testNotCVs() {
        XCTAssertNil(DocumentKind.detect("""
        Мы ищем тестировщика игр. Требования к кандидату: опыт работы от двух лет.
        Образование: техническое. Навыки: Python, SQL. Пишите на jobs@example.com. 2024 - 2025
        """))
        XCTAssertNil(DocumentKind.detect("Договор аренды квартиры № 15. Арендодатель передаёт Арендатору квартиру. Срок 2024 – 2025, a@b.ru"))
        XCTAssertNil(DocumentKind.detect("Статья про образование в Испании: опыт работы учителей с 2010 - 2015 годов и навыки учеников в школе."))
        XCTAssertNil(DocumentKind.detect("CV"))
    }
}

final class DocumentStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testNameWordsAreTakenApart() {
        XCTAssertTrue(DocumentRelevance.nameWords("MyResume.pdf").isSuperset(of: ["my", "resume"]))
        XCTAssertTrue(DocumentRelevance.nameWords("AlexeyCV2024.pdf").isSuperset(of: ["alexey", "cv", "2024"]))
        XCTAssertTrue(DocumentRelevance.nameWords("моё_Резюме-2024").isSuperset(of: ["мое", "резюме", "2024"]))
    }

    func testNamesKindAndYo() throws {
        let store = try DocumentStore(embedderName: "test", directory: directory)
        let folder = try store.addFolder(name: "f", bookmark: Data(), isDirectory: true)
        func save(_ path: String, _ text: String) throws {
            try store.saveDocument(folderId: folder, path: path, name: (path as NSString).lastPathComponent, size: 1, modified: 1,
                                   chunks: [NewChunk(page: nil, text: text, vector: [1, 0])], usedOCR: false, error: nil,
                                   kind: DocumentKind.detect(text))
        }
        try save("Alexey_QA_2024.txt", DocumentKindTests.hiddenCV)
        try save("Резюме/Для студии.txt", "тестирование игр")
        try save("Счёт.txt", "Счёт за свёклу")

        let names = Dictionary(uniqueKeysWithValues: store.names().map { ($0.fileName, $0) })
        XCTAssertEqual(names["Alexey_QA_2024.txt"]?.kind, .resume)
        XCTAssertTrue(names["Для студии.txt"]?.path.contains("резюме") ?? false)
        XCTAssertNil(names["Счёт.txt"]?.kind)
        XCTAssertEqual(store.keywordMatches(terms: ["свекл"]).count, 1)
        XCTAssertEqual(store.keywordMatches(terms: ["счет"]).count, 1)

        // A re-read file keeps its id, so «Подходит» marks stay with it.
        let id = names["Счёт.txt"]?.documentId
        try save("Счёт.txt", "Новый текст")
        XCTAssertEqual(store.names().first { $0.fileName == "Счёт.txt" }?.documentId, id)
        XCTAssertTrue(store.keywordMatches(terms: ["свекл"]).isEmpty)
    }

    func testMeaningThresholdFollowsTheQuery() {
        let few: [Float] = [0.84, 0.78, 0.77]
        XCTAssertEqual(DocumentRelevance.semanticThreshold(scores: few), 0.86)
        let many: [Float] = [0.845, 0.79, 0.785, 0.78, 0.78, 0.775, 0.77, 0.77, 0.76]
        XCTAssertEqual(DocumentRelevance.semanticThreshold(scores: many), 0.83, accuracy: 0.001)
    }

    func testPaymentAcrossLanguages() {
        let groups = DocumentRelevance.termGroups(words: ["rent", "payment"])
        XCTAssertTrue(DocumentRelevance.isTextMatch(groups: groups, words: DocumentRelevance.words("Ежемесячная арендная плата")))
        XCTAssertFalse(DocumentRelevance.isTextMatch(groups: groups, words: DocumentRelevance.words("Аренда платья на вечер")))
        XCTAssertTrue(QuerySynonyms.alternatives(for: "платье").isEmpty)
    }

    func testShortLatinWordsMatchWhole() {
        let groups = DocumentRelevance.termGroups(words: ["рейс"])
        XCTAssertFalse(DocumentRelevance.isTextMatch(groups: groups, words: DocumentRelevance.words("volume control")))
        XCTAssertTrue(DocumentRelevance.isTextMatch(groups: groups, words: DocumentRelevance.words("Vol Paris Valence")))
    }
}

final class WordBinaryReaderTests: XCTestCase {
    func testReadsOldWordFile() throws {
        let deflated = try XCTUnwrap(Data(base64Encoded: Self.sample))
        let data = try (deflated as NSData).decompressed(using: .zlib) as Data
        let text = try WordBinaryReader.text(from: data)
        XCTAssertTrue(text.contains("Опыт работы: тестировщик игр"), text)
        XCTAssertTrue(text.contains("Education: University, 2017"), text)
        XCTAssertTrue(text.contains("ёжик"), text)
        // A damaged file is an error, never a crash.
        for cut in stride(from: 0, to: data.count, by: 257) {
            _ = try? WordBinaryReader.text(from: data.prefix(cut))
        }
        var broken = [UInt8](data)
        for i in stride(from: 24, to: broken.count, by: 7) { broken[i] = 0xEE }
        XCTAssertThrowsError(try WordBinaryReader.text(from: Data(broken)))
        XCTAssertThrowsError(try WordBinaryReader.text(from: Data("not word".utf8)))
    }

    /// A small Word 97 document made with LibreOffice, raw deflate.
    private static let sample = "7VndT1xFFD9zd1h2aQvLstJKsdzSFZDytVDogrWF5aN8SFkKBWutDbCL3Qq7yC6KiQ+NxsSHmuBH4ouJMcEnjUH9A/RF30x96UPf6qOJaarRhz6U9TdzZ+kNhXJ3IU2xe8iPmTt755wzZ86cOTP3t+uFt778ruR3WkfPk41Wk06ym9oYUJB6cBFpqm01mUymmpNZ2lV0T5ViDjnmLwcQc54LOAAnkAfsAfYC+4B8NecuVWZp99JZiuEvQTp1UxTlPL1N6VAxPMbMz0qfVYvvWaWs/Mzlp+J3uuu/wNgCqBBwA0WAB3hK+gTRfuAA8DRQAhwESoFngENAmZJ7GGW5qntRPgtUAJVAFfAcUA0cBWqAWqAOqAcaAB/QCDQBx4BmoAU4DviBVqBN7mdEJ4AXgJPAKaAd6AACQCfQBXQDPcBpoBfoA/qBAeBFYBA4AwwBQWAYOAuMAKPAOWAMGAdeAs4DLwMX1BgvPmYxk0EbW57hQ3anJn3iJ8M1esT8DUam5mPx2HRCH4/Nh2q7Yq8vzIajCekTgyOirSs2JT1B1OvwIH+v89M/rd+/sbUvMiONyJjc8Lg8cLlwPzMR9nb9ldSk3e2YrRii2ixN0IzyY5+Xqr2swyu8KFBNQ/02GgY6+w/QbK+Tx4FgP6doL3ckgFf7c2gCv13qbeUP1aWHVssYaaxHrp9eCkNmiCKIq6/JlVNARct3yLO8SHYvw+oY6rdDsB2CS0kINASVwo8DLsHnmFx/AegfQlTW4V9hWkSMFivPRe6QhzFwxLpbvoY2nepdjLmZjjqHr0YoLt/VsEYF71z4ezn4lrN2qV8ntJvDGxHwj0r93OC2KPXbC/3c0iAtDia6ivFfdLAKOcJGViEjRR/6haRO4qlI9jIkjcn3AmxMRogg7B+m6bV5SOAvjJ7mEeUhehhjIWkZByzjgAYeWMYBng6o4JFW7pPjk0FIeq0IU0sOI3KJ+scOWsta+1SpuUwNQSOyydB2uniJWXGzUZhpFsrGofQZlG+hFFunGI4wXjP4WPHjEUzkLE2ip3DGpgpr0jtguIhy4IjQuHDrPsIBJqHpvDS4Mck65Iclr2kLYxqwW9NuHH2jCIQLst95cNWx9MJSnlgEERGGLfLqka4Shp6CV1xYTNjIlfl4U3zMNmz1LjGWkTaXmrejzaAsY3K7icFeQiPxTsr+YivixBwfIvL+DHe6zDYIl8pze+STTS6G95ZsD7TaVI9KG+mywilL29loGnae57qIoVucpLQ1ufqwXFA4jLbRvky33v/i77tDl11ff+Sgo5U/3BRy31H5IVP5lVPlUXkqP9qj8h6RK4ZUvjinhvrHPSP309QY2k3yrNQ3oj+/YmxQd8Jud9w/ms2jdoJ86pyIzUxE/RsYzcmLqT7//nPflnl2gdxlmKrbTfX19IH8f1st4NsWoo14x5OO82iGlfNVuXZzg+dPte07Z0mGPK5jLiZNfSs041SQpf8nlazzv0dFGt3MGj9LWXqi6RA/xQd4gOvUzhu4j59EfYC3IZcK8GbegSc/b0drI+9DrQ3v+XkTWvZRN/KTBZoyJeii1zmUEXpTpuVx1BI4sNWgvRFphY+OI58pQ28/+DVLqR5dp3Ia5i2Se7nMd7L0CEmd/rP0RBIT898GzKt8/1/zr5s/ZGnXUZ6HbF6a8K5dE4oLXFstnWig9iBRIKhR2cq7dfrKLx2HV6K8HDiyFOVeoAm/VzVSfoP1869o0W78euPzuoOuTz7D+bfm7rfi+0DOurZXyPjOwRRcprPuZu2PE+3k9z8xzvXfEDbqI66mru5PLeBOeeU4R0M0SVfSv5aBVYVETuo22CJdWQsgQzSD3T5jr4R0IdeWhnyhb+qk76NRZCCTGeuQr+Sn8/1P6OrLNeo5NIIsaFZe+oq5F3f65pv61NeBzagK8lPfDK3K14FvVH1cygpRF8opqUlY+qHl02cG4z8CpO59ch6QnJ49/BnIFzEjsYNreDvff/8D"
}

final class PhotoTextTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testSmallTextDoesNotHideAPhoto() throws {
        let db = try IndexDatabase(model: "test", directory: directory)
        let long = DocumentKindTests.hiddenCV
        try db.insert(PhotoRecord(id: "page", created: nil, latitude: nil, longitude: nil, vector: [1, 0], text: long, coarseLength: 200))
        try db.insert(PhotoRecord(id: "street", created: nil, latitude: nil, longitude: nil, vector: [0, 1],
                                  text: String(repeating: "магазин ", count: 20), coarseLength: 15))
        XCTAssertTrue(db.isTextHeavy(row: 0))
        XCTAssertFalse(db.isTextHeavy(row: 1))
        XCTAssertEqual(db.rows(of: .resume), [0])
        XCTAssertTrue(db.idsWithOldText().isEmpty)

        let reopened = try IndexDatabase(model: "test", directory: directory)
        XCTAssertEqual(reopened.rows(of: .resume), [0])
        XCTAssertFalse(reopened.isTextHeavy(row: 1))
        reopened.remove(ids: ["page"])
        XCTAssertTrue(reopened.rows(of: .resume).isEmpty)
    }

    func testYoOnPhotos() throws {
        let db = try IndexDatabase(model: "test", directory: directory)
        try db.insert(PhotoRecord(id: "a", created: nil, latitude: nil, longitude: nil, vector: [1, 0], text: "Свёкла и мёд"))
        XCTAssertEqual(db.textMatches(words: ["мед"]), [0])
        XCTAssertEqual(db.textMatches(words: ["свёкла"]), [0])
    }
}

final class MailUnderstandingTests: XCTestCase {
    private func makeStore() throws -> MailStore {
        try MailStore(path: FileManager.default.temporaryDirectory.appendingPathComponent("mail-\(UUID().uuidString).sqlite").path)
    }
    private func message(_ id: String, _ subject: String, to: String = "me@example.com", labels: [String] = ["INBOX"],
                         files: [String] = [], day: Double = 0) -> MailMessage {
        MailMessage(id: id, threadId: id, subject: subject, sender: "Anna <anna@example.com>", recipients: to,
                    date: Date(timeIntervalSince1970: 1_700_000_000 + day * 86_400), snippet: "", body: "text", labels: labels, attachments: files)
    }

    func testLowercaseCVAttachmentsAndRecipients() async throws {
        let store = try makeStore()
        try await store.insert([
            message("glued", "Hello", files: ["AlexeyCV.pdf"]),
            message("studio", "Привет", to: "Game Studio <hr@playstudio.example>", labels: ["SENT"]),
            message("other", "Обед"),
        ])
        let cv = await store.search(words: ["cv"], queryVector: nil, model: nil, filter: nil)
        XCTAssertEqual(cv.map(\.id), ["glued"])
        let to = await store.search(words: ["playstudio"], queryVector: nil, model: nil, filter: nil)
        XCTAssertEqual(to.map(\.id), ["studio"])
    }

    func testSentHintsAndNewest() async throws {
        let store = try makeStore()
        try await store.insert([
            message("old", "Моё резюме", to: "Игровая компания <hr@example.com>", labels: ["SENT"], day: 1),
            message("new", "Моё резюме", to: "Банк <bank@example.com>", labels: ["SENT"], day: 5),
            message("in", "Ваше резюме", day: 9),
        ])
        let r = SearchRequest.parse("резюме, которое я отправлял в игровую компанию")
        let hits = await store.search(words: r.words, queryVector: nil, model: nil, filter: nil,
                                      hints: r.hints, newestFirst: r.newestFirst, sentFirst: r.wantsSent)
        XCTAssertEqual(hits.first?.id, "old")
        XCTAssertEqual(hits.last?.id, "in")
        let newest = await store.search(words: ["резюме"], queryVector: nil, model: nil, filter: nil, newestFirst: true)
        XCTAssertEqual(newest.map(\.id), ["in", "new", "old"])
    }
}

final class VoiceTests: XCTestCase {
    func testPhraseBeforeAPauseIsKept() {
        var t = TranscriptAssembler()
        t.update("найди")
        t.update("найди моё резюме")
        t.update("найди моё резюме", endsPhrase: true)
        t.update("за прошлый")
        t.update("за прошлый год")
        XCTAssertEqual(t.text, "найди моё резюме за прошлый год")
    }

    func testResetWithoutAMark() {
        var t = TranscriptAssembler()
        t.update("покажи фото собаки")
        t.update("на")
        t.update("на пляже")
        XCTAssertEqual(t.text, "покажи фото собаки на пляже")
    }

    func testRewritingIsNotANewPhrase() {
        var t = TranscriptAssembler()
        t.update("моё Сири")
        t.update("моё CV")
        t.update("моё CV за год", endsPhrase: true)
        t.update("Моё CV за год и письма")
        XCTAssertEqual(t.text, "Моё CV за год и письма")
    }

    func testOnlyClearMistakesAreLearned() {
        XCTAssertTrue(VoiceFixes.isMishearing(heard: "сиви", sent: "CV"))
        XCTAssertTrue(VoiceFixes.isMishearing(heard: "алисой", sent: "Alice"))
        XCTAssertFalse(VoiceFixes.isMishearing(heard: "собака", sent: "dog"))
        XCTAssertFalse(VoiceFixes.isMishearing(heard: "собаку", sent: "собаки"))
        XCTAssertFalse(VoiceFixes.isMishearing(heard: "кошка", sent: "мошка"))
    }
}
