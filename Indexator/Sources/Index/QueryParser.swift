// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pulls time expressions out of a query ("летом 2024", "в прошлом месяце",
// "march") and turns them into a filter. What is left goes to semantic search.

import Foundation

struct DateFilter: Equatable {
    var from: Date?
    var to: Date?
    var months: Set<Int> = []   // used when no year is given: "летом" = any summer
    var day: Int? = nil         // "5 мая" without a year: that day in any year
    var label: String

    func matches(seconds: Double, month: UInt8) -> Bool {
        if seconds.isNaN { return false }
        if let from, seconds < from.timeIntervalSince1970 { return false }
        if let to, seconds >= to.timeIntervalSince1970 { return false }
        if !months.isEmpty && !months.contains(Int(month)) { return false }
        if let day, Calendar.current.component(.day, from: Date(timeIntervalSince1970: seconds)) != day { return false }
        return true
    }

    /// The same check for a plain date (documents, mail).
    func matches(_ date: Date) -> Bool {
        matches(seconds: date.timeIntervalSince1970, month: UInt8(Calendar.current.component(.month, from: date)))
    }

    /// The single calendar year the filter covers, e.g. «резюме 2024» also means a file named "CV 2024".
    var year: Int? {
        guard let from, let to else { return nil }
        let first = Calendar.current.component(.year, from: from)
        return Calendar.current.component(.year, from: to.addingTimeInterval(-1)) == first ? first : nil
    }
}

struct ParsedQuery: Equatable {
    var text: String
    var dateFilter: DateFilter?
}

enum QueryParser {
    /// Whole word forms, not prefixes: «маяк» and «майка» are not May.
    private static let monthForms: [String: Int] = {
        var forms: [String: Int] = [
            "март": 3, "марта": 3, "марте": 3, "марту": 3, "мартом": 3,
            "май": 5, "мая": 5, "мае": 5, "маю": 5, "маем": 5,
            "август": 8, "августа": 8, "августе": 8, "августу": 8, "августом": 8,
            "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6,
            "july": 7, "august": 8, "september": 9, "october": 10, "november": 11, "december": 12,
        ]
        let soft = [("январ", 1), ("феврал", 2), ("апрел", 4), ("июн", 6), ("июл", 7),
                    ("сентябр", 9), ("октябр", 10), ("ноябр", 11), ("декабр", 12)]
        for (stem, month) in soft {
            for ending in ["ь", "я", "е", "ю", "ём", "ем"] { forms[stem + ending] = month }
        }
        return forms
    }()

    private static let seasonForms: [String: ([Int], String)] = {
        var forms: [String: ([Int], String)] = [
            "winter": ([12, 1, 2], "зима"), "spring": ([3, 4, 5], "весна"), "summer": ([6, 7, 8], "лето"),
            "autumn": ([9, 10, 11], "осень"),
        ]
        for w in ["зима", "зимы", "зиме", "зиму", "зимой"] { forms[w] = ([12, 1, 2], "зима") }
        for w in ["весна", "весны", "весне", "весну", "весной"] { forms[w] = ([3, 4, 5], "весна") }
        for w in ["лето", "летом"] { forms[w] = ([6, 7, 8], "лето") }
        for w in ["осень", "осени", "осенью"] { forms[w] = ([9, 10, 11], "осень") }
        let endings = ["ий", "яя", "ее", "ие", "его", "ей", "их", "им", "ем", "юю", "ими"]
        for (stem, value) in [("зимн", ([12, 1, 2], "зима")), ("весенн", ([3, 4, 5], "весна")),
                              ("летн", ([6, 7, 8], "лето")), ("осенн", ([9, 10, 11], "осень"))] {
            for ending in endings { forms[stem + ending] = value }
        }
        return forms
    }()

    /// Words that only make sense next to a date and are dropped when they touch one.
    private static let dateGlue: Set<String> = [
        "в", "во", "на", "за", "с", "от", "году", "год", "года", "г", "прошлом", "прошлой", "прошлую", "прошлым", "прошлого",
        "этом", "этой", "этого", "in", "on", "of", "from", "during", "last", "this", "year", "the",
    ]

    private static let numbers: [String: Int] = [
        "один": 1, "одну": 1, "два": 2, "две": 2, "пару": 2, "пара": 2, "три": 3, "четыре": 4, "пять": 5, "шесть": 6,
        "семь": 7, "восемь": 8, "девять": 9, "десять": 10, "a": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
    ]

    private enum Unit { case day, week, month, year }
    private static let units: [String: Unit] = [
        "день": .day, "дня": .day, "дней": .day, "day": .day, "days": .day,
        "неделя": .week, "неделю": .week, "недели": .week, "недель": .week, "неделе": .week, "week": .week, "weeks": .week,
        "месяц": .month, "месяца": .month, "месяцев": .month, "месяце": .month, "month": .month, "months": .month,
        "год": .year, "года": .year, "лет": .year, "году": .year, "year": .year, "years": .year,
    ]

    static func parse(_ query: String, now: Date = Date(), calendar: Calendar = .current) -> ParsedQuery {
        let tokens = query.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        let lower = tokens.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }

        var used = Set<Int>()
        var year: Int?
        var months: Set<Int> = []
        var day: Int?
        var labels: [String] = []
        var relative: (from: Date, to: Date, label: String)?

        func add(_ c: Calendar.Component, _ v: Int, to d: Date) -> Date { calendar.date(byAdding: c, value: v, to: d)! }
        let today = calendar.startOfDay(for: now)
        let tomorrow = add(.day, 1, to: today)

        func monthRange(offset: Int) -> (Date, Date) {
            let start = calendar.date(from: calendar.dateComponents([.year, .month], from: now))!
            let from = add(.month, offset, to: start)
            return (from, add(.month, 1, to: from))
        }
        func yearRange(_ y: Int) -> (Date, Date) {
            let from = calendar.date(from: DateComponents(year: y, month: 1, day: 1))!
            return (from, add(.year, 1, to: from))
        }
        func setRelative(_ range: (Date, Date), _ label: String, _ indexes: Range<Int>) {
            relative = (range.0, range.1, label)
            used.formUnion(indexes)
        }
        let currentYear = calendar.component(.year, from: now)

        /// The calendar month, year or days `count` units back.
        func ago(_ count: Int, _ unit: Unit) -> (Date, Date) {
            switch unit {
            case .day: return (add(.day, -count, to: today), add(.day, 1 - count, to: today))
            case .week: return (add(.day, -7 * count - 3, to: today), add(.day, -7 * count + 4, to: today))
            case .month: return monthRange(offset: -count)
            case .year: return yearRange(currentYear - count)
            }
        }
        /// From `count` units back until now.
        func recent(_ count: Int, _ unit: Unit) -> (Date, Date) {
            switch unit {
            case .day: return (add(.day, -count, to: today), tomorrow)
            case .week: return (add(.day, -7 * count, to: today), tomorrow)
            case .month: return (add(.month, -count, to: today), tomorrow)
            case .year: return (add(.year, -count, to: today), tomorrow)
            }
        }

        for i in lower.indices where relative == nil {
            let word = lower[i]
            func at(_ offset: Int) -> String? { i + offset < lower.count ? lower[i + offset] : nil }
            switch word {
            case "сегодня", "сегодняшний", "сегодняшние", "today":
                setRelative((today, tomorrow), "сегодня", i..<(i + 1)); continue
            case "вчера", "вчерашний", "вчерашние", "yesterday":
                setRelative((add(.day, -1, to: today), today), "вчера", i..<(i + 1)); continue
            case "позавчера":
                setRelative((add(.day, -2, to: today), add(.day, -1, to: today)), "позавчера", i..<(i + 1)); continue
            default: break
            }
            // «прошлая неделя», «за этот год», "last month"
            let isLast = word.hasPrefix("прошл") && word != "прошло" || word == "last"
            let isThis = ["этот", "этом", "этого", "эта", "эту", "этой", "this"].contains(word)
            if let next = at(1), isLast || isThis {
                if let unit = units[next], unit != .day {
                    let label: String
                    switch unit {
                    case .week: label = isLast ? "прошлая неделя" : "эта неделя"
                    case .month: label = isLast ? "прошлый месяц" : "этот месяц"
                    default: label = isLast ? "прошлый год" : "этот год"
                    }
                    let range: (Date, Date)
                    switch unit {
                    case .week:
                        // Calendar weeks from Monday, the way people mean them.
                        let monday = add(.day, -((calendar.component(.weekday, from: today) + 5) % 7), to: today)
                        range = isLast ? (add(.day, -7, to: monday), monday) : (monday, tomorrow)
                    case .month: range = monthRange(offset: isLast ? -1 : 0)
                    default: range = yearRange(isLast ? currentYear - 1 : currentYear)
                    }
                    setRelative(range, label, i..<(i + 2))
                    continue
                }
                // «прошлым летом», «в прошлом мае»: the most recent finished or running one.
                if isLast, let season = seasonForms[next]?.0 ?? monthForms[next].map({ [$0] }) {
                    let start = season[0]
                    var y = currentYear
                    var from = calendar.date(from: DateComponents(year: y, month: start, day: 1))!
                    while from > now || add(.month, season.count, to: from) > now {
                        y -= 1
                        from = calendar.date(from: DateComponents(year: y, month: start, day: 1))!
                    }
                    setRelative((from, add(.month, season.count, to: from)), "\(word) \(next)", i..<(i + 2))
                    continue
                }
                if isLast, next.hasPrefix("выходн") || next == "weekend" {
                    let weekday = calendar.component(.weekday, from: today) // 1 = Sunday
                    let sunday = add(.day, weekday == 1 ? -7 : -(weekday - 1), to: today)
                    setRelative((add(.day, -1, to: sunday), add(.day, 1, to: sunday)), "прошлые выходные", i..<(i + 2))
                    continue
                }
            }
            // «за последний месяц», «за последние три недели»
            if word.hasPrefix("последн"), let next = at(1) {
                if let unit = units[next] {
                    setRelative(recent(1, unit), "\(word) \(next)", i..<(i + 2)); continue
                }
                if let n = Int(next) ?? numbers[next], (1...100).contains(n), let u = at(2), let unit = units[u] {
                    setRelative(recent(n, unit), "\(word) \(next) \(u)", i..<(i + 3)); continue
                }
            }
            // «два года назад», «неделю назад», «полгода назад», "3 days ago"
            if word == "полгода", at(1) == "назад" {
                setRelative((add(.month, -8, to: today), add(.month, -4, to: today)), "полгода назад", i..<(i + 2)); continue
            }
            if let unit = units[word], let next = at(1), next == "назад" || next == "ago" {
                setRelative(ago(1, unit), "\(word) \(next)", i..<(i + 2)); continue
            }
            if let n = Int(word) ?? numbers[word], (1...100).contains(n), let u = at(1), let unit = units[u],
               let next = at(2), next == "назад" || next == "ago" {
                setRelative(ago(n, unit), "\(word) \(u) \(next)", i..<(i + 3)); continue
            }
        }

        for (i, word) in lower.enumerated() where !used.contains(i) {
            if word.count == 4, let y = Int(word), (1990...2100).contains(y) {
                year = y
                used.insert(i)
                continue
            }
            if let month = monthForms[word] {
                months.insert(month)
                used.insert(i)
                if i > 0, !used.contains(i - 1), let d = Int(lower[i - 1]), (1...31).contains(d) {
                    day = d
                    used.insert(i - 1)
                    labels.append("\(d) \(word)")
                } else {
                    labels.append(word)
                }
                continue
            }
            if let season = seasonForms[word] {
                months.formUnion(season.0)
                labels.append(season.1)
                used.insert(i)
            }
        }

        var filter: DateFilter?
        if let relative {
            filter = DateFilter(from: relative.from, to: relative.to, label: relative.label)
        } else if let year {
            let (from, to) = yearRange(year)
            filter = DateFilter(from: from, to: to, months: months, day: day, label: (labels + [String(year)]).joined(separator: " "))
        } else if !months.isEmpty {
            filter = DateFilter(from: nil, to: nil, months: months, day: day, label: labels.joined(separator: " "))
        }

        guard filter != nil else {
            return ParsedQuery(text: query.trimmingCharacters(in: .whitespaces), dateFilter: nil)
        }

        // Prepositions go only when they touch the date: «собака на пляже летом» keeps its «на».
        var changed = true
        while changed {
            changed = false
            for i in lower.indices where !used.contains(i) && dateGlue.contains(lower[i]) {
                let isYearWord = ["году", "год", "года", "г", "year"].contains(lower[i])
                if used.contains(i + 1) || (isYearWord && used.contains(i - 1)) {
                    used.insert(i)
                    changed = true
                }
            }
        }
        let rest = tokens.enumerated().filter { !used.contains($0.offset) }.map(\.element).joined(separator: " ")
        return ParsedQuery(text: rest, dateFilter: filter)
    }
}
