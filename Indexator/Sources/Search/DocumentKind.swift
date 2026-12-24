// SPDX-License-Identifier: GPL-3.0-or-later
//
// Recognizes what a document is from its own text. A CV rarely says "CV": it has a
// name, work experience, education and skills, so «резюме» could not find
// "Alexey_QA_2024.pdf". Rules only, no model: fast, offline and easy to check.
// Used for documents and for text found on photos.

import Foundation

enum DocumentKind: String {
    case resume

    /// Bumped when the rules change, so stored texts are classified again.
    static let version = 1

    private struct Section {
        /// Counted anywhere in the text: phrases that hardly mean anything else.
        let phrases: [String]
        /// Counted only as a heading: at the start of a line or sentence, then ":" or a line end.
        let headings: [String]
    }

    private static let experience = Section(
        phrases: ["опыт работы", "профессиональный опыт", "трудовая деятельность", "work experience", "professional experience",
                  "employment history", "work history", "experiencia laboral", "experiencia profesional", "expérience professionnelle",
                  "expériences professionnelles", "experiência profissional"],
        headings: ["опыт", "experience", "employment", "career", "карьера", "experiencia", "expérience", "expériences"])
    private static let education = Section(
        phrases: ["formación académica", "высшее образование", "formação académica"],
        headings: ["образование", "education", "academic background", "formación", "educación", "formation", "formations", "études", "formação"])
    private static let skills = Section(
        phrases: ["ключевые навыки", "профессиональные навыки", "key skills", "technical skills", "core skills"],
        headings: ["навыки", "умения", "компетенции", "технологии", "skills", "technologies", "tools", "habilidades", "competencias",
                   "compétences", "competências"])
    private static let languages = Section(
        phrases: ["знание языков", "иностранные языки", "владение языками"],
        headings: ["языки", "languages", "idiomas", "langues"])
    private static let about = Section(
        phrases: ["curriculum vitae"],
        headings: ["обо мне", "о себе", "about me", "summary", "professional summary", "profile", "perfil", "profil", "sobre mí",
                   "резюме", "resume", "cv"])
    /// What job ads say and CVs do not.
    private static let vacancy = [
        "we are looking for", "we're looking for", "we offer", "join our", "what we offer", "you will be responsible",
        "мы ищем", "мы предлагаем", "требования к кандидату", "откликнуться", "buscamos", "ofrecemos", "nous recherchons", "nous offrons",
    ]

    static func detect(_ text: String) -> DocumentKind? {
        // A CV is short; the beginning of a book is enough to say it is not one.
        let t = String(text.prefix(12_000)).lowercased().replacingOccurrences(of: "ё", with: "е")
        guard t.count >= 60 else { return nil }
        if vacancy.contains(where: { t.contains($0) }) { return nil }

        let hasExperience = found(experience, in: t)
        let hasEducation = found(education, in: t)
        let hasSkills = found(skills, in: t)
        let hasAbout = found(about, in: t)
        guard (hasExperience && (hasEducation || hasSkills)) || (hasAbout && hasEducation && hasSkills) else { return nil }

        let contact = matches("[a-z0-9._%+-]+@[a-z0-9.-]+\\.[a-z]{2,}|\\+\\d[\\d ()-]{8,}\\d", t)
        let period = matches("(19|20)\\d\\d\\s*(г\\.?)?\\s*[-–—]\\s*((\\d\\d[./])?(19|20)\\d\\d|н\\.? ?в|по н|наст|present|now|current|actual|aujourd|presente)", t)
        let signs = [hasExperience, hasEducation, hasSkills, found(languages, in: t), hasAbout, contact, period]
        return signs.filter { $0 }.count >= 4 ? .resume : nil
    }

    private static func found(_ section: Section, in text: String) -> Bool {
        if section.phrases.contains(where: { text.contains($0.replacingOccurrences(of: "ё", with: "е")) }) { return true }
        let words = section.headings.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return matches("(^|[\\n.;|•])[ \\t#*•–—-]*(\(words))[ \\t*]*(:|\\n|$|[-–—|])", text)
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: - In a query

    /// Words that name the kind; anything else in the query is then a hint, not a condition.
    private static let queryWords: Set<String> = ["резюме", "cv", "resume", "résumé", "resumes", "cvs", "curriculum", "сиви"]
    /// «файл с моим опытом работы» is a CV too. Compared by word beginnings.
    private static let queryPhrases: [[String]] = [
        ["опыт", "работ"], ["трудов", "биограф"], ["work", "experience"], ["curriculum", "vitae"], ["work", "history"],
    ]

    /// The kind a query asks for and the positions of the words that say so.
    static func inQuery(_ words: [String]) -> (kind: DocumentKind, used: Set<Int>)? {
        let lower = words.map { $0.lowercased() }
        for phrase in queryPhrases where lower.count >= phrase.count {
            for i in 0...(lower.count - phrase.count) where phrase.indices.allSatisfy({ lower[i + $0].hasPrefix(phrase[$0]) }) {
                return (.resume, Set(i..<(i + phrase.count)))
            }
        }
        let named = lower.indices.filter { queryWords.contains(lower[$0]) }
        return named.isEmpty ? nil : (.resume, Set(named))
    }

    /// Words that name the kind in a file name or text.
    var names: [String] { ["резюме", "cv", "resume", "résumé", "curriculum"] }
}
