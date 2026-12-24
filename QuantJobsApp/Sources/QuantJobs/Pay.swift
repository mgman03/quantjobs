import Foundation

/// One pay range a posting states — "$58 – $70 an hour", or a Greenhouse
/// pay-transparency field. Kept in the posting's own unit and currency; the
/// hourly figures beside it exist only so different postings can be compared.
struct PayRange: Hashable, Sendable, Codable {
    enum Unit: String, Sendable, Codable {
        case hour, week, month, year
    }

    var min: Double
    var max: Double
    /// ISO code: "USD", "EUR", "GBP", …
    var currency: String
    var unit: Unit
    /// The board's label for it ("SF Bay Area Hourly Rate"), or empty.
    var label: String = ""

    /// Internship ranges come per hour, week, month and year — Databricks says
    /// $54–60 an hour, Virtu $5,000 a week, Jump $200,000 a year — so they are
    /// compared per hour of a 40-hour week.
    static let hoursPer: [Unit: Double] = [.hour: 1, .week: 40, .month: 2080.0 / 12, .year: 2080]

    var hourlyMin: Double { min / (Self.hoursPer[unit] ?? 1) }
    var hourlyMax: Double { max / (Self.hoursPer[unit] ?? 1) }

    /// What the posting said, tidied: "$200,000 – $250,000 a year".
    var stated: String {
        let lo = Pay.money(min, currency), hi = Pay.money(max, currency)
        let per: String = switch unit {
        case .hour: "an hour"
        case .week: "a week"
        case .month: "a month"
        case .year: "a year"
        }
        return min == max ? "\(lo) \(per)" : "\(lo) – \(hi) \(per)"
    }
}

enum Pay {

    // MARK: Reading what boards send

    /// Greenhouse's `pay_input_ranges`, asked for with `pay_transparency=true`.
    /// Amounts are in cents; the unit is only ever in the free-text title
    /// ("Hourly Rate", "Annual Base Salary Range"), so it is read from there.
    static func greenhouse(_ ranges: Any?) -> [PayRange] {
        guard let ranges = ranges as? [[String: Any]] else { return [] }
        return dedupe(ranges.compactMap { r in
            guard let lo = number(r["min_cents"]), let hi = number(r["max_cents"]) else { return nil }
            let title = (r["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Kept as a label only when it is one: "SF Bay Area Hourly Rate"
            // says where the range applies, but Scale AI's is a paragraph of
            // legal text that would bury the number beside it.
            // "Hourly Rate", "Pay Range" and the like are dropped from the end:
            // the unit is already printed beside the number, and what is left
            // ("SF Bay Area") is the part worth reading.
            let label = title.count <= 40
                ? title.replacingOccurrences(
                    of: #"(?i)[\s:]*\b(?:(?:local|zone \d+|us|annual|base|hourly|monthly|weekly|salary|pay|compensation|wage|rate|range)\b[\s:]*)+$"#,
                    with: "", options: .regularExpression)
                : ""
            return make(lo / 100, hi / 100, currency: r["currency_type"] as? String ?? "USD",
                        unit: unitWord(in: title), label: label)
        })
    }

    /// Ashby's `compensation.summaryComponents`, asked for with
    /// `includeCompensation=true`. Equity and bonus components carry no amount
    /// worth comparing, so only cash pay is kept.
    static func ashby(_ compensation: Any?) -> [PayRange] {
        guard let c = compensation as? [String: Any],
              let parts = c["summaryComponents"] as? [[String: Any]] else { return [] }
        let skipped: Set<String> = ["EquityCashValue", "EquityPercentage", "Bonus", "Commission"]
        return dedupe(parts.compactMap { p in
            guard !skipped.contains(p["compensationType"] as? String ?? ""),
                  let lo = number(p["minValue"]), let hi = number(p["maxValue"]) else { return nil }
            // "1 YEAR", "1 MONTH", "1 HOUR"
            let interval = (p["interval"] as? String ?? "").lowercased()
            return make(lo, hi, currency: p["currencyCode"] as? String ?? "USD",
                        unit: unitWord(in: interval), label: "")
        })
    }

    /// Lever's `salaryRange`, when a board fills it in: `interval` is
    /// "per-hour-wage", "per-month-salary", "per-year-salary".
    static func lever(_ range: Any?) -> [PayRange] {
        guard let r = range as? [String: Any],
              let lo = number(r["min"]), let hi = number(r["max"]) else { return [] }
        let interval = (r["interval"] as? String ?? "").replacingOccurrences(of: "-", with: " ")
        return [make(lo, hi, currency: r["currency"] as? String ?? "USD",
                     unit: unitWord(in: interval), label: "")].compactMap { $0 }
    }

    // MARK: Reading prose

    /// Ranges stated in a description. Postings word it every way there is —
    /// all from real internship postings:
    ///
    ///     The estimated US hourly rate for this role is $58 - $70 an hour
    ///     Anticipated New York weekly base salary range $3,500-5,700.
    ///     The minimum and maximum salary for this position is €3500 - €3700 monthly
    ///     Current anticipated annual base salary range: $43 - $48/hour
    ///     The base salary range is 240,000 USD - 379,500 USD.
    ///
    /// Only ranges: a lone figure in prose is as likely a fund size or a bonus
    /// as a wage, and a range with a currency on it almost never is either.
    static func parse(_ text: String) -> [PayRange] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        var out: [PayRange] = []
        for regex in [symbolFirst, codeAfter, codeFirst] {
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                func group(_ name: String) -> String? {
                    let r = m.range(withName: name)
                    return r.location == NSNotFound ? nil : ns.substring(with: r)
                }
                guard var lo = group("lo").flatMap(amount), var hi = group("hi").flatMap(amount)
                else { continue }
                if group("klo") != nil { lo *= 1000 }
                if group("khi") != nil || (group("klo") != nil && hi < lo) { hi *= 1000 }
                let currency = code(group("sym") ?? group("code") ?? group("tail") ?? "$")

                // The unit written right after the numbers wins over one earlier
                // in the sentence: "annual base salary range: $43 - $48/hour" is
                // an hourly rate under a template's heading.
                let after = ns.substring(with: NSRange(
                    location: m.range.upperBound,
                    length: Swift.min(40, ns.length - m.range.upperBound)))
                let before = ns.substring(with: NSRange(
                    location: Swift.max(0, m.range.location - 90),
                    length: m.range.location - Swift.max(0, m.range.location - 90)))
                // "$5-10 million" in a sentence about the fund, not a wage.
                if after.range(of: #"^\s*(?:million|billion|mm|bn|m)\b"#,
                               options: [.regularExpression, .caseInsensitive]) != nil { continue }
                let unit = unitRightAfter(after) ?? lastUnitWord(in: before) ?? byMagnitude(hi)
                guard let unit, let range = make(lo, hi, currency: currency, unit: unit, label: "")
                else { continue }
                out.append(range)
            }
        }
        // Single figures. Quant firms mostly state one number — "Base Salary:
        // $250,000", "$300,000 per year", "$24.50 USD per hour" — so a lone
        // figure counts when a pay word comes shortly before it, or an hourly,
        // weekly or monthly unit right after. Never when a bonus, relocation or
        // housing word sits between the pay word and the number.
        let taken = out.isEmpty ? [] : [symbolFirst, codeAfter, codeFirst]
            .flatMap { $0.matches(in: text, range: NSRange(location: 0, length: ns.length)) }.map(\.range)
        for m in single.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard !taken.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) else { continue }
            func group(_ name: String) -> String? {
                let r = m.range(withName: name)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            guard var value = (group("v") ?? group("v2")).flatMap(amount) else { continue }
            if group("k") != nil { value *= 1000 }
            let after = ns.substring(with: NSRange(location: m.range.upperBound,
                                                   length: Swift.min(40, ns.length - m.range.upperBound)))
            if after.range(of: #"^\s*(?:million|billion|mm|bn|m|b)\b"#,
                           options: [.regularExpression, .caseInsensitive]) != nil { continue }
            let start = Swift.max(0, m.range.location - 90)
            let before = ns.substring(with: NSRange(location: start, length: m.range.location - start)).lowercased()
            let stated = unitRightAfter(after)
            var payWord = false
            if let r = before.range(of: #"(salary|\bpay\b|compensation|hourly rate|\bwage|\brate\b)"#,
                                    options: [.regularExpression, .backwards]) {
                payWord = before[r.upperBound...].range(
                    of: #"bonus|sign[- ]?on|relocation|housing|stipend|equity|stock|401"#,
                    options: .regularExpression) == nil
            }
            guard payWord || (stated != nil && stated != .year) else { continue }
            let unit = stated ?? lastUnitWord(in: before) ?? byMagnitude(value)
            let currency = code(group("sym") ?? group("code") ?? "$")
            if let unit, let range = make(value, value, currency: currency, unit: unit, label: "") {
                out.append(range)
            }
        }
        return dedupe(out)
    }

    // MARK: Showing it

    /// The Pay column: every stated range in one currency, per hour, so a
    /// column of them reads as comparable. "$58–70/hr".
    static func column(_ ranges: [PayRange]) -> String? {
        guard let first = mainCurrency(ranges) else { return nil }
        let same = ranges.filter { $0.currency == first.currency }
        let lo = same.map(\.hourlyMin).min() ?? first.hourlyMin
        let hi = same.map(\.hourlyMax).max() ?? first.hourlyMax
        let a = money(lo.rounded(), first.currency)
        let b = money(hi.rounded(), first.currency, symbol: false)
        let span = lo.rounded() == hi.rounded() ? "\(a)/hr" : "\(a)–\(b)/hr"
        // A merged row can span currencies — a New York and a London office.
        // The column shows one; the rest are in the tooltip and the panel.
        return Set(ranges.map(\.currency)).count > 1 ? span + " …" : span
    }

    /// Dollars when any range is in dollars, else the first range's currency.
    private static func mainCurrency(_ ranges: [PayRange]) -> PayRange? {
        ranges.first { $0.currency == "USD" } ?? ranges.first
    }

    /// For sorting by pay: the hourly midpoint, roughly in dollars. The rates
    /// are approximate on purpose — they only decide the order of rows, and a
    /// posting's own currency is what the app shows.
    static func sortKey(_ ranges: [PayRange]) -> Double {
        guard let first = mainCurrency(ranges) else { return -1 }
        let same = ranges.filter { $0.currency == first.currency }
        let mid = ((same.map(\.hourlyMin).min() ?? 0) + (same.map(\.hourlyMax).max() ?? 0)) / 2
        return mid * (roughUSD[first.currency] ?? 1)
    }

    private static let roughUSD: [String: Double] = [
        "USD": 1, "EUR": 1.08, "GBP": 1.27, "CHF": 1.12, "CAD": 0.73,
        "AUD": 0.66, "SGD": 0.74, "HKD": 0.13, "JPY": 0.0067, "INR": 0.012,
        "CNY": 0.14, "TWD": 0.031,
    ]

    static func money(_ value: Double, _ currency: String, symbol: Bool = true) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        f.maximumFractionDigits = value.rounded() == value ? 0 : 2
        f.minimumFractionDigits = value.rounded() == value ? 0 : 2
        let digits = f.string(from: NSNumber(value: value)) ?? "\(value)"
        guard symbol else { return digits }
        switch currency {
        case "USD": return "$" + digits
        case "EUR": return "€" + digits
        case "GBP": return "£" + digits
        default: return "\(currency) " + digits
        }
    }

    // MARK: Internals

    private static let num = #"\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)?"#
    private static let dash = #"\s*(?:-|–|—|to)\s*"#
    private static let codes = "USD|EUR|GBP|CHF|CAD|AUD|SGD|HKD|JPY|INR|CNY|TWD"

    /// "$58 - $70", "$3,500-5,700", "€3500 - €3700", "$171K – $190K", "$40-45/hr"
    private static let symbolFirst = try! NSRegularExpression(pattern:
        #"(?<sym>[$£€])\s?(?<lo>"# + num + #")\s?(?<klo>[kK]\b)?"# + dash
        + #"(?:[$£€])?\s?(?<hi>"# + num + #")\s?(?<khi>[kK]\b)?(?:\s?\(?(?<tail>"# + codes + #")\)?)?"#)

    /// "$250,000", "$24.50 USD", "300,000 USD"
    private static let single = try! NSRegularExpression(pattern:
        #"(?:(?<sym>[$£€])\s?(?<v>"# + num + #")\s?(?<k>[kK]\b)?|(?<![$£€\d,.])(?<v2>"# + num
        + #")\s?(?<code>"# + codes + #"))"#)

    /// "SGD 72,000 - SGD 72,000", "CHF 8,000 – 9,000"
    private static let codeFirst = try! NSRegularExpression(pattern:
        #"(?<code>"# + codes + #")\s?(?<lo>"# + num + #")\s?(?<klo>[kK]\b)?"# + dash
        + #"(?:"# + codes + #")?\s?(?<hi>"# + num + #")\s?(?<khi>[kK]\b)?"#)

    /// "240,000 USD - 379,500 USD"
    private static let codeAfter = try! NSRegularExpression(pattern:
        #"(?<![$£€\d,.])(?<lo>"# + num + #")\s?(?<code>"# + codes + #")"# + dash
        + #"(?<hi>"# + num + #")\s?(?:"# + codes + #")"#)

    private static func make(_ lo: Double, _ hi: Double, currency: String,
                             unit: PayRange.Unit?, label: String) -> PayRange? {
        guard lo > 0, hi >= lo, let unit = unit ?? byMagnitude(hi) else { return nil }
        let range = PayRange(min: lo, max: hi, currency: currency.uppercased(), unit: unit, label: label)
        // Nothing an internship or a graduate role pays falls outside this per
        // hour; anything that does is a misread — a fund size, a year, a phone
        // number with a dash in it.
        guard range.hourlyMax >= 8, range.hourlyMax <= 600 else { return nil }
        return range
    }

    private static func dedupe(_ ranges: [PayRange]) -> [PayRange] {
        var seen = Set<String>()
        return ranges.filter {
            seen.insert("\($0.min)|\($0.max)|\($0.currency)|\($0.unit)").inserted
        }
    }

    private static func number(_ any: Any?) -> Double? {
        switch any {
        case let n as NSNumber: n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
    }

    private static func amount(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: ",", with: ""))
    }

    private static func code(_ symbolOrCode: String) -> String {
        switch symbolOrCode {
        case "$": "USD"
        case "€": "EUR"
        case "£": "GBP"
        default: symbolOrCode.uppercased()
        }
    }

    /// A unit named at the very start of what follows the numbers:
    /// "/hr", "per hour", "an hour", " (USD) per year", "weekly".
    private static func unitRightAfter(_ text: String) -> PayRange.Unit? {
        let lead = text.lowercased()
            .replacingOccurrences(of: #"^[\s(),.]*(?:usd|eur|gbp)?[\s()]*"#, with: "",
                                  options: .regularExpression)
        let patterns: [(String, PayRange.Unit)] = [
            (#"^(?:/\s*h(?:ou)?r\b|per\s+hour|an\s+hour|hourly|/\s*hour)"#, .hour),
            (#"^(?:/\s*w(?:ee)?k\b|per\s+week|a\s+week|weekly)"#, .week),
            (#"^(?:/\s*mo(?:nth)?\b|per\s+month|a\s+month|monthly)"#, .month),
            (#"^(?:/\s*y(?:ea)?r\b|per\s+(?:year|annum)|a\s+year|annually|yearly)"#, .year),
        ]
        return patterns.first { lead.range(of: $0.0, options: .regularExpression) != nil }?.1
    }

    /// The last unit word in a stretch of text — "hourly pay range for this
    /// position is", "weekly base salary range".
    private static func lastUnitWord(in text: String) -> PayRange.Unit? {
        let lower = text.lowercased()
        let words: [(String, PayRange.Unit)] = [
            (#"\bhour(?:ly)?\b"#, .hour), (#"\bweek(?:ly)?\b"#, .week),
            (#"\bmonth(?:ly)?\b"#, .month), (#"\b(?:annual(?:ly)?|year(?:ly)?|per annum)\b"#, .year),
        ]
        var best: (end: String.Index, unit: PayRange.Unit)?
        for (pattern, unit) in words {
            var from = lower.startIndex
            while let r = lower.range(of: pattern, options: .regularExpression, range: from..<lower.endIndex) {
                if best == nil || r.upperBound > best!.end { best = (r.upperBound, unit) }
                from = r.upperBound
            }
        }
        return best?.unit
    }

    /// For a label or interval that names its unit outright.
    private static func unitWord(in text: String) -> PayRange.Unit? {
        unitRightAfter(text) ?? lastUnitWord(in: text)
    }

    /// No unit anywhere: a figure under a few hundred is an hourly rate and one
    /// in the tens of thousands a salary. Between the two it could be a week or
    /// a month, and a guess there would be worse than saying nothing.
    private static func byMagnitude(_ high: Double) -> PayRange.Unit? {
        if high <= 300 { return .hour }
        if high >= 20_000 { return .year }
        return nil
    }
}

/// A link to the Levels.fyi page for this firm and this kind of role, for the
/// self-reported pay a posting doesn't state. Only a link: their data is
/// theirs, and they ask that it be read there rather than copied.
///
/// Internships have pages of their own — /internships/Jane-Street/
/// Software-Engineer-Intern/ — and everything else lives under
/// /companies/jane-street/salaries/software-engineer. Both name the firm as it
/// is written, with dots dropped and spaces turned to dashes ("D. E. Shaw" is
/// D-E-Shaw), which is how this roster writes it too.
enum LevelsFYI {
    /// The roles Levels.fyi has pages for, as far as postings here go.
    enum Role {
        case software, quantDeveloper, quantResearch, quantTrader, data, hardware

        var name: String {
            switch self {
            case .software: "Software Engineer"
            case .quantDeveloper: "Quantitative Developer"
            case .quantResearch: "Quantitative Research"
            case .quantTrader: "Quantitative Trader"
            case .data: "Data Scientist"
            case .hardware: "Hardware Engineer"
            }
        }

        /// The full-time page. Levels.fyi files quant researchers under data
        /// science and quant developers under software; it has no trader page
        /// per firm, so traders get the firm's overview.
        var fullTimePath: String? {
            switch self {
            case .software: "software-engineer"
            case .quantDeveloper: "software-engineer/title/quantitative-developer"
            case .quantResearch: "data-scientist/title/quantitative-researcher"
            case .data: "data-scientist"
            case .hardware: "hardware-engineer"
            case .quantTrader: nil
            }
        }
    }

    /// Read from the title first — it is what the posting says — and the
    /// category only where the title is generic. "Trading Systems Engineer"
    /// is software, not trading, so an engineer or developer is never a trader.
    static func role(of job: Job) -> Role {
        let t = job.title.lowercased()
        let builds = t.contains("engineer") || t.contains("developer") || t.contains("software")
        if t.contains("quant") && (t.contains("developer") || t.contains(" dev")) { return .quantDeveloper }
        if (t.contains("quant") && t.contains("research")) || job.matchedCategories.contains("quant-research")
            && !builds { return .quantResearch }
        if (t.contains("trader") || job.matchedCategories.contains("quant-trading")) && !builds {
            return .quantTrader
        }
        if t.contains("data scien") { return .data }
        if t.contains("fpga") || t.contains("asic") || t.contains("hardware")
            || (job.matchedCategories.contains("hardware") && !t.contains("software")) { return .hardware }
        return .software
    }

    static func link(for job: Job) -> (url: URL, label: String)? {
        let words = job.company
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }
        let role = role(of: job)
        if job.level == "intern" {
            let path = role.name.replacingOccurrences(of: " ", with: "-") + "-Intern"
            guard let url = URL(string: "https://www.levels.fyi/internships/"
                                + words.joined(separator: "-") + "/\(path)/") else { return nil }
            return (url, "\(role.name) Intern pay at \(job.company)")
        }
        let base = "https://www.levels.fyi/companies/"
            + words.joined(separator: "-").lowercased() + "/salaries"
        guard let path = role.fullTimePath, let url = URL(string: base + "/" + path) else {
            return URL(string: base).map { ($0, "Pay at \(job.company)") }
        }
        return (url, "\(role.name) pay at \(job.company)")
    }
}
