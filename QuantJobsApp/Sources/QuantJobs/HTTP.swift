import Foundation
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking   // URLSession lives here off Apple platforms
#endif

/// Thin wrapper over URLSession with the same retry policy the Python CLI uses:
/// a 4xx is a real answer (bad token) and fails immediately, everything else
/// gets a couple of backed-off retries before giving up.
enum HTTP {

    /// Some networks advertise WPAD but never serve its PAC file. Foundation
    /// waits for that lookup before sending any board requests, while a direct
    /// connection succeeds immediately. Keep normal proxy behavior elsewhere.
    static func configureProxy(_ cfg: URLSessionConfiguration) {
        #if canImport(SystemConfiguration)
        let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        if (settings["ProxyAutoConfigEnable"] as? NSNumber)?.boolValue == true,
           let pac = settings["ProxyAutoConfigURLString"] as? String,
           URL(string: pac)?.host?.lowercased() == "wpad" {
            cfg.connectionProxyDictionary = [:]
        }
        #endif
    }

    /// A host that can't be found, refuses the connection or stays silent past
    /// the timeout won't answer a second later either: retrying those is what
    /// made one unreachable board cost a minute and a half. Dropped connections
    /// and server errors keep the full retries; Meta, the one source that times
    /// out under its own load, has a second pass of its own.
    static func notWorthRetrying(_ error: Error, attempt: Int) -> Bool {
        let e = error as NSError
        guard e.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed, NSURLErrorTimedOut].contains(e.code)
    }

    /// "Too many requests" is the one 4xx that is not an answer: Workday sends
    /// it when several of its tenants are read at once, and failing there
    /// dropped Intel, Micron, KLA and others from a run. Wait as long as the
    /// server asks — at most ten seconds — or back off as for a 5xx.
    static func waitAfter429(_ response: URLResponse, attempt: Int) -> Double {
        let asked = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        return min(10, asked ?? 1.5 * Double(attempt + 1) + Double.random(in: 0...1))
    }

    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        // Fifteen seconds of silence: no board here takes longer than a few to
        // start answering, and at 25 with two retries a host that had gone
        // dark (SIG's job board, December 2026) held every launch for 80s.
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        cfg.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept": "application/json, text/html;q=0.9",
        ]
        cfg.httpMaximumConnectionsPerHost = 6
        configureProxy(cfg)
        return URLSession(configuration: cfg)
    }()

    /// A second session for the one adapter that makes hundreds of requests to
    /// a single host.
    ///
    /// The shared session allows six connections per host, which is polite for
    /// a board that answers in one request and is the entire bottleneck for one
    /// that needs eight hundred and fifty. Measured against Meta, same postings
    /// every time: six connections 92s, twelve 65s, twenty 39s. Kept separate
    /// rather than raising the shared cap, because every other board here wants
    /// one request and none of them should hit a host twenty ways at once.
    static let bulkSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        cfg.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept": "application/json, text/html;q=0.9",
        ]
        cfg.httpMaximumConnectionsPerHost = 20
        configureProxy(cfg)
        return URLSession(configuration: cfg)
    }()

    static func data(_ urlString: String, method: String? = nil, body: Data? = nil,
                     headers: [String: String] = [:],
                     retries: Int = 2,
                     using session: URLSession? = nil) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw FetchError.misconfigured("bad URL: \(urlString)")
        }

        var last: FetchError = .transport("unknown")
        for attempt in 0...retries {
            var req = URLRequest(url: url)
            if let body {
                req.httpMethod = "POST"
                req.httpBody = body
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            // Named explicitly for the one caller that PUTs; a body still
            // implies POST, which is every board API here.
            if let method { req.httpMethod = method }
            // Some in-house careers APIs only answer with their own referer.
            for (field, value) in headers {
                req.setValue(value, forHTTPHeaderField: field)
            }

            do {
                let (data, response) = try await (session ?? Self.session).data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 200
                if code == 429, attempt < retries {
                    last = .http(code)
                    try await Task.sleep(for: .seconds(Self.waitAfter429(response, attempt: attempt)))
                    continue
                }
                if (400..<500).contains(code) { throw FetchError.http(code) }
                if code >= 500 {
                    last = .http(code)
                } else {
                    return data
                }
            } catch let e as FetchError {
                throw e                       // 4xx — don't burn retries on it
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last = .transport((error as NSError).localizedDescription)
                if Self.notWorthRetrying(error, attempt: attempt) { throw last }
            }

            if attempt < retries {
                try await Task.sleep(for: .milliseconds(1500 * (attempt + 1)))
            }
        }
        throw last
    }

    /// The start of a page, read only until `markers` have all appeared in
    /// order (or `limit` bytes), with the rest of the download cancelled.
    ///
    /// Meta's posting pages grew to a megabyte each, of which the JobPosting
    /// data is the first five kilobytes; it ignores Range requests, so reading
    /// whole pages took the ~120 a launch refreshes from seconds to 50. Off
    /// Apple platforms there is no streaming API in Foundation, so this falls
    /// back to the whole page — only the scheduled fetch runs there.
    static func head(_ urlString: String, until markers: [String], limit: Int = 262_144,
                     headers: [String: String] = [:], retries: Int = 2,
                     using session: URLSession? = nil) async throws -> Data {
        #if canImport(Darwin)
        guard let url = URL(string: urlString) else {
            throw FetchError.misconfigured("bad URL: \(urlString)")
        }
        let needles = markers.map { Data($0.utf8) }
        var last: FetchError = .transport("unknown")
        for attempt in 0...retries {
            var req = URLRequest(url: url)
            for (field, value) in headers { req.setValue(value, forHTTPHeaderField: field) }
            do {
                let (bytes, response) = try await (session ?? Self.session).bytes(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 200
                if code == 429, attempt < retries {
                    bytes.task.cancel()
                    last = .http(code)
                    try await Task.sleep(for: .seconds(Self.waitAfter429(response, attempt: attempt)))
                    continue
                }
                if (400..<500).contains(code) { bytes.task.cancel(); throw FetchError.http(code) }
                if code >= 500 {
                    bytes.task.cancel()
                    last = .http(code)
                } else {
                    var buffer = Data()
                    buffer.reserveCapacity(16_384)
                    var next = 0                    // index of the marker being looked for
                    var searchFrom = 0
                    for try await byte in bytes {
                        buffer.append(byte)
                        // Check every so often rather than on each byte.
                        if buffer.count % 1024 == 0 || buffer.count >= limit {
                            while next < needles.count,
                                  let r = buffer.range(of: needles[next],
                                                       in: max(0, searchFrom - needles[next].count)..<buffer.count) {
                                searchFrom = r.upperBound
                                next += 1
                            }
                            if next == needles.count || buffer.count >= limit { break }
                        }
                    }
                    bytes.task.cancel()
                    return buffer
                }
            } catch let e as FetchError {
                throw e
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last = .transport((error as NSError).localizedDescription)
                if Self.notWorthRetrying(error, attempt: attempt) { throw last }
            }
            if attempt < retries {
                try await Task.sleep(for: .milliseconds(1500 * (attempt + 1)))
            }
        }
        throw last
        #else
        return try await data(urlString, headers: headers, retries: retries, using: session)
        #endif
    }

    static func json(_ urlString: String, body: Data? = nil,
                     headers: [String: String] = [:],
                     using session: URLSession? = nil) async throws -> Any {
        let raw = try await data(urlString, body: body, headers: headers,
                                 using: session)
        do {
            return try JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])
        } catch {
            throw FetchError.badPayload("bad JSON (\(error.localizedDescription))")
        }
    }

    static func object(_ urlString: String, body: Data? = nil,
                       headers: [String: String] = [:],
                       using session: URLSession? = nil) async throws -> [String: Any] {
        guard let d = try await json(urlString, body: body, headers: headers,
                                     using: session) as? [String: Any] else {
            throw FetchError.badPayload("expected a JSON object")
        }
        return d
    }
}

// MARK: - Small helpers shared by the adapters

enum Clean {

    /// A JSON scalar as text, whether the board sent a string or a number.
    ///
    /// Worth a helper because `as? String` on a numeric field yields nil, and
    /// the fallback is usually "" — which is invisible until it lands in a URL.
    /// Wolverine serves `"ID": 336`, so every posting got the same empty job
    /// link, and since a posting is identified by its URL the whole board
    /// deduplicated down to one row.
    static func scalar(_ v: Any?) -> String {
        switch v {
        case let s as String: s
        case let n as NSNumber:
            // 336, not 336.0 — an integral double in a URL is a broken link.
            n.doubleValue == n.doubleValue.rounded() && abs(n.doubleValue) < 1e15
                ? String(n.int64Value) : n.stringValue
        default: ""
        }
    }

    /// Strip tags and entities out of an HTML description, collapse whitespace.
    static func html(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "" }
        var t = entities(s)
        t = t.replacingOccurrences(of: "<[^>]+>", with: " ",
                                   options: [.regularExpression])
        t = t.replacingOccurrences(of: "\\s+", with: " ",
                                   options: [.regularExpression])
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let namedEntities = [
        "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'",
        "&apos;": "'", "&nbsp;": " ", "&ndash;": "–", "&mdash;": "—",
        "&rsquo;": "’", "&lsquo;": "‘", "&ldquo;": "“", "&rdquo;": "”",
        "&hellip;": "…", "&bull;": "•",
    ]

    /// Compiled once. This runs over every posting's text on every scrape, so
    /// rebuilding the pattern per call was paying for a regex compile tens of
    /// thousands of times a run.
    private static let numericEntity =
        try! NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);")

    static func entities(_ s: String) -> String {
        var t = s
        for (k, v) in namedEntities { t = t.replacingOccurrences(of: k, with: v) }
        // Numeric entities: &#8217; / &#x2019;
        guard t.contains("&#") else { return t }
        let rx = numericEntity
        let ns = t as NSString
        var out = ""
        var cursor = 0
        for m in rx.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor,
                                              length: m.range.location - cursor))
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            let digits = ns.substring(with: m.range(at: 2))
            if let code = UInt32(digits, radix: hex ? 16 : 10),
               let scalar = Unicode.Scalar(code) {
                out.append(Character(scalar))
            }
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    /// Normalise the many date shapes these APIs emit down to YYYY-MM-DD.
    static func isoDate(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull:
            return ""
        case let n as NSNumber:
            // Lever hands back epoch millis.
            let secs = n.doubleValue / 1000
            guard secs > 0, secs < 4_102_444_800 else { return "" }
            return Job.dateFormatter.string(from: Date(timeIntervalSince1970: secs))
        default:
            let s = String(describing: v!)
            guard s.count >= 10 else { return "" }
            let head = String(s.prefix(10))
            return Job.dateFormatter.date(from: head) != nil ? head : ""
        }
    }
}

/// Caps how many requests may be in flight against one host at a time.
///
/// Workday needs this: every tenant sits behind the same front end, a board is
/// dozens of round trips because pages cap at 20, and the app fetches those
/// pages five at a time with boards running in parallel. Without a cap a full
/// run puts dozens of requests on Workday at once, and it starts resetting
/// connections — a run once reported seven Workday boards broken that each
/// answered fine on their own.
actor RequestGate {

    private let limit: Int
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if active < limit { active += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        // Hand the slot straight to whoever is queued rather than dropping the
        // count and making them race for it.
        if waiting.isEmpty { active -= 1 } else { waiting.removeFirst().resume() }
    }

    /// Runs `body` holding a slot, releasing it however `body` ends.
    ///
    /// Deliberately `nonisolated`: the body runs in the caller's context, so a
    /// non-Sendable payload like Workday's `[String: Any]` never has to cross
    /// the actor boundary. Only the slot bookkeeping hops onto the actor.
    nonisolated func run<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        do {
            let value = try await body()
            await release()
            return value
        } catch {
            await release()
            throw error
        }
    }
}
