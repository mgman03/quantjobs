import Foundation

/// Pay that only a posting's own page states.
///
/// A refresh reads each board's list, and most lists say nothing about pay:
/// Greenhouse keeps it in descriptions a list request leaves out, Workday on
/// each job's detail, Stripe and Google on the posting page. Of 41 US
/// internships, a list-only refresh found pay on 2.
///
/// So after a refresh, internship and new-grad postings not already carrying
/// pay are read one at a time from the cleanest source each board offers. What
/// comes back is kept in .pay-cache.json by posting URL: each posting is read
/// once. One that stated nothing is asked again after a week in the US, where
/// the law says it should, and after a month elsewhere — outside the US only
/// Stripe stated pay in a sample of sixty, so asking often would be waste.
enum PayLookup {

    struct Entry: Codable, Sendable {
        /// YYYY-MM-DD
        var checked: String
        var pay: [PayRange]
    }

    /// The boards a single posting can be read from.
    static let sources: Set<ATS> = [.greenhouse, .workday, .stripe, .google,
                                    .optiver, .twosigma, .deshaw, .meta]

    /// More would only make the first refresh after an install slow; whatever
    /// is left over is picked up by the next one.
    static let perRun = 300

    static func candidates(_ jobs: [Job], cache: [String: Entry], today: String) -> [Job] {
        let now = Job.dateFormatter.date(from: today) ?? Date()
        func daysAgo(_ n: Double) -> String {
            Job.dateFormatter.string(from: now.addingTimeInterval(-n * 86_400))
        }
        let (week, month) = (daysAgo(7), daysAgo(30))
        var seen = Set<String>()
        // US postings first: they are the ones that usually answer.
        let wanted = jobs.filter { job in
            guard sources.contains(job.ats), job.pay == nil,
                  job.level == "intern" || job.level == "newgrad",
                  seen.insert(job.url).inserted else { return false }
            guard let entry = cache[job.url] else { return true }
            let us = job.places.contains(where: { $0.country == "US" })
            return entry.pay.isEmpty && entry.checked < (us ? week : month)
        }
        let us = wanted.filter { $0.places.contains(where: { $0.country == "US" }) }
        let rest = wanted.filter { !$0.places.contains(where: { $0.country == "US" }) }
        return Array((us + rest).prefix(perRun))
    }

    /// The posting's pay, `[]` when it states none, nil when it couldn't be
    /// asked — a failed request is not an answer, so it isn't cached.
    static func fetch(_ job: Job, company: Company?) async -> [PayRange]? {
        do {
            switch job.ats {
            case .greenhouse:
                guard let token = company?.token, !token.isEmpty,
                      let id = match(#"(?:gh_jid=|/jobs/)(\d+)"#, in: job.url) else { return nil }
                let d = try await HTTP.object(
                    "https://boards-api.greenhouse.io/v1/boards/\(token)/jobs/\(id)?pay_transparency=true")
                let stated = Pay.greenhouse(d["pay_input_ranges"])
                return stated.isEmpty ? Pay.parse(Clean.html(d["content"] as? String)) : stated

            case .workday:
                // The posting URL is https://host/en-US/<site>/job/…, and the
                // detail is the same path under /wday/cxs/<tenant>/<site>.
                guard let host = company?.host, let tenant = company?.tenant,
                      let site = company?.site,
                      let path = job.url.range(of: "/\(site)/job/").map({ job.url[$0.lowerBound...] })
                else { return nil }
                let d = try await HTTP.object("https://\(host)/wday/cxs/\(tenant)\(path)")
                let info = d["jobPostingInfo"] as? [String: Any]
                return Pay.parse(Clean.html(info?["jobDescription"] as? String))

            case .meta:
                // The pay sits in the page's own data, not its text:
                // "compensation_amount_minimum":"$7,650\/month". Meta only
                // answers what looks like a browser navigating.
                // Up to just past the maximum, two thirds into the megabyte page.
                let page = String(decoding: try await HTTP.head(
                    job.url, until: ["compensation_amount_maximum", "\","], limit: 1_500_000,
                    headers: Adapters.browserHeaders, retries: 1), as: UTF8.self)
                    .replacingOccurrences(of: "\\/", with: "/")
                guard let lo = match(#""compensation_amount_minimum":"([^"]+)""#, in: page),
                      let hi = match(#""compensation_amount_maximum":"([^"]+)""#, in: page)
                else { return [] }
                // "$7,650/month" and "$12,667/month" -> "$7,650 - $12,667 per month"
                func amount(_ s: String) -> String { String(s.split(separator: "/").first ?? "") }
                let per = lo.split(separator: "/").dropFirst().first.map { " per \($0)" } ?? ""
                return Pay.parse("Pay: \(amount(lo)) - \(amount(hi))\(per)")

            case .stripe, .google, .optiver, .twosigma, .deshaw:
                // All render the posting server-side, pay section included:
                // Optiver's "Base Salary Range $200,000 — $200,000 USD", Two
                // Sigma's "$4,325/Week", D. E. Shaw's "monthly base salary of
                // $13,000".
                let page = String(decoding: try await HTTP.data(job.url, retries: 1), as: UTF8.self)
                // Only what the page shows. Google's also embeds a dozen other
                // postings in its scripts, each with its own "US: $X - $Y", and
                // for a posting stating nothing the first of those was being
                // taken as its pay — a Taipei internship with a US salary.
                let visible = page.replacingOccurrences(
                    of: #"(?is)<script\b.*?</script>|<style\b.*?</style>"#, with: " ",
                    options: .regularExpression)
                let stated = Pay.parse(Clean.html(visible))
                return job.ats == .google ? Array(stated.prefix(1)) : stated

            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    private static func match(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
