import Foundation

/// Early-career base salaries US employers filed with the Department of Labor
/// for H-1B hires — built from its public disclosure data by
/// tools/build-filings.py. See that script for what is kept.
///
/// The filings are the firm's own figures, not self-reports, and they cover
/// exactly the firms whose postings state nothing: Jane Street, Citadel, SIG,
/// Apple. But they are full-time roles only — interns aren't on H-1Bs — and base
/// salary only, so they stand in for a new-grad posting's pay, never an
/// internship's, and are always labelled as filings.
struct Filings: Decodable, Sendable {

    struct Group: Decodable, Sendable {
        var role: String
        var city: String
        var state: String
        var n: Int
        var p25: Double
        var median: Double
        var p75: Double
    }

    /// What the app shows: one place's figures, or the firm's US-wide pool.
    struct Estimate: Sendable, Equatable {
        var place: String
        var n: Int
        var p25: Double
        var median: Double
        var p75: Double

        var column: String { "H-1B " + (Pay.column([yearly(median)]) ?? "") }
        /// For a row outside the US, where a bare "H-1B" read as local pay.
        var foreignColumn: String { "US " + column }
        var stated: String {
            "\(Pay.money(median, "USD")) a year median, \(n) filing\(n == 1 ? "" : "s") in \(place)"
        }
        var spread: String {
            "middle half \(Pay.money(p25, "USD"))–\(Pay.money(p75, "USD"))"
        }
        private func yearly(_ v: Double) -> PayRange {
            PayRange(min: v, max: v, currency: "USD", unit: .year)
        }
    }

    var firms: [String: [Group]] = [:]
    var latestBegin = ""

    enum CodingKeys: String, CodingKey {
        case firms
        case latestBegin = "_latestBegin"
    }

    static let empty = Filings()

    /// Where the scheduled workflow publishes the rebuilt table. A fork changes
    /// this alongside Updater.repo and SharedLedger.url.
    static let url = "https://raw.githubusercontent.com/mgman03/quantjobs/main/filings.json"

    /// For a full-time posting stating no pay: the same firm and kind of role
    /// in the posting's own city when there are filings there, else pooled
    /// across the firm's US filings for that kind of role.
    func estimate(for job: Job) -> Estimate? {
        guard job.level != "intern", let groups = firms[job.company] else { return nil }
        let kind = "\(LevelsFYI.role(of: job))"
        let same = groups.filter { $0.role == kind }
        guard !same.isEmpty else { return nil }

        for place in job.places where place.country == "US" {
            if let g = same.first(where: {
                $0.city.caseInsensitiveCompare(place.city) == .orderedSame
                    && $0.state == place.regionAbbr
            }) {
                return Estimate(place: "\(g.city), \(g.state)", n: g.n,
                                p25: g.p25, median: g.median, p75: g.p75)
            }
        }
        // Pooled: medians weighted by how many filings each place has; the
        // spread is the widest of theirs, which overstates it rather than
        // inventing a precision the summary doesn't carry.
        let n = same.reduce(0) { $0 + $1.n }
        let median = same.reduce(0) { $0 + $1.median * Double($1.n) } / Double(n)
        return Estimate(place: "the US", n: n, p25: same.map(\.p25).min() ?? median,
                        median: median.rounded(), p75: same.map(\.p75).max() ?? median)
    }
}

extension ConfigStore {
    /// A checkout's copy, written by tools/build-filings.py.
    static var filingsURL: URL { directory.appendingPathComponent("filings.json") }
    /// The copy fetched from the repository; see `refreshFilings`.
    static var fetchedFilingsURL: URL { directory.appendingPathComponent(".filings.json") }

    /// The newest of the three copies there can be — fetched, the checkout's,
    /// the bundle's — judged by the latest filing each one covers.
    static func loadFilings() -> Filings {
        [fetchedFilingsURL, filingsURL, seedBundle?.url(forResource: "filings", withExtension: "json")]
            .compactMap { url in
                url.flatMap { try? Data(contentsOf: $0) }
                    .flatMap { try? JSONDecoder().decode(Filings.self, from: $0) }
            }
            .max { $0.latestBegin < $1.latestBegin } ?? .empty
    }

    /// The repository's filings.json, which a scheduled workflow rebuilds when
    /// the Department of Labor publishes a quarter — so an installed app gets
    /// new figures without being rebuilt. Asked at most once a week; returns
    /// whether a copy newer than what was loaded arrived.
    static func refreshFilings(newerThan current: String) async -> Bool {
        let fm = FileManager.default
        if let modified = (try? fm.attributesOfItem(atPath: fetchedFilingsURL.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 7 * 86_400 { return false }
        guard let data = try? await HTTP.data(Filings.url, retries: 1),
              let fetched = try? JSONDecoder().decode(Filings.self, from: data)
        else { return false }
        try? data.write(to: fetchedFilingsURL, options: .atomic)
        return fetched.latestBegin > current
    }
}
