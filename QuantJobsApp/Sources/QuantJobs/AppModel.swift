import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    typealias BoardRunner = @Sendable ([Company], Bool,
        @escaping @Sendable (BoardResult) async -> Void) async -> Void
    @ObservationIgnored private let runBoards: BoardRunner

    init(runBoards: @escaping BoardRunner = { companies, deep, receive in
        await Scraper.run(companies, deep: deep, onBoard: receive)
    }) {
        self.runBoards = runBoards
    }

    // MARK: config

    var companies: [Company] = []
    var categories: [JobCategory] = []
    var selectedCategoryIDs: Set<String> = ["swe"]
    // An empty selection intentionally shows no result rows. Keep the old
    // "all" setting readable so existing users retain a broad selection.
    var selectedCategoryID: String {
        get { selectedCategoryIDs.sorted().first ?? "none" }
        set {
            selectedCategoryIDs = newValue == "all" ? Set(navCategories.map(\.name))
                : newValue == "none" ? [] : [newValue]
        }
    }

    func toggleCategory(_ name: String) {
        list = .results
        guard navCategories.contains(where: { $0.name == name }) else { return }
        if selectedCategoryIDs.contains(name) {
            selectedCategoryIDs.remove(name)
        } else {
            selectedCategoryIDs.insert(name)
        }
    }

    var selectedCategory: JobCategory? {
        navCategories.first { $0.name == selectedCategoryID }
    }

    // MARK: query

    var level: Level = .intern
    var locationFilter = ""
    var sinceDays: Int? = nil
    var newOnly = false
    var deep = false
    var search = ""
    var tagFilter: String? = nil       // the finer descriptive tags
    var recordState = true
    /// Fold the same role at several offices into one row.
    var mergeRoles = true

    /// Both empty means unrestricted. Cities are only ever offered from within
    /// the chosen continents, so the two behave as one drill-down.
    var continentFilter: Set<String> = []
    var cityFilter: Set<String> = []

    /// The two broad buckets the firm list is organised into.
    static let groups = ["quant", "bigtech"]

    static func groupLabel(_ tag: String?) -> String {
        switch tag {
        case "quant": "Quant"
        case "bigtech": "Big Tech"
        default: "All Firms"
        }
    }

    /// Descriptive tags worth offering, with the two group tags left out —
    /// choosing quant vs big tech is what the Firms picker is for.
    var allTags: [String] {
        let pool = companies.filter(\.enabled)
        return Set(pool.flatMap(\.tags))
            .subtracting(Self.groups)
            .sorted()
    }

    func firmCount(inGroup group: String?) -> Int {
        companies.filter { c in
            guard c.enabled, c.isConfigured else { return false }
            guard let group else { return true }
            return c.tags.contains(group)
        }.count
    }

    var query: ScrapeQuery {
        ScrapeQuery(
            category: selectedCategory ?? JobCategory(name: "all", description: "",
                                                      include: [], exclude: []),
            level: level,
            locations: locationFilter
                .split(whereSeparator: { $0 == "," || $0 == ";" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty },
            sinceDays: sinceDays, newOnly: newOnly, deep: deep, search: search,
            tag: tagFilter,
            continents: continentFilter, cities: cityFilter)
    }

    // MARK: - Places on offer

    /// Continents present in the current results, with a count each.
    /// Derived from the scrape rather than hard-coded, so the list only ever
    /// offers somewhere you could actually apply.
    var availableContinents: [(name: String, count: Int)] { placeTallies.continents }

    /// Cities inside the chosen continents (or everywhere, if none chosen).
    var availableCities: [(name: String, country: String, count: Int)] { placeTallies.cities }

    private struct PlaceTallies {
        var continents: [(name: String, count: Int)] = []
        var cities: [(name: String, country: String, count: Int)] = []
    }

    // Each picker used to walk every posting on every redraw, rebuilding the
    // query once per posting — two more full passes per keystroke on top of the
    // list's own.
    @ObservationIgnored private var placeTalliesKey = ""
    @ObservationIgnored private var placeTalliesCache = PlaceTallies()

    private var placeTallies: PlaceTallies {
        // Everything passesNonPlaceFilters and the city scoping read.
        let key = "\(resultsVersion)|\(search)|\(tagFilter ?? "-")|\(newOnly)|"
            + "\(query.cutoffDate ?? "-")|\(continentFilter.sorted().joined(separator: ","))"
        if key == placeTalliesKey { return placeTalliesCache }

        // Everything except the place filters, so the pickers can show what
        // choosing each option would actually get you.
        var q = query
        q.continents = []
        q.cities = []
        let cutoff = q.cutoffDate
        let texts = q.search.isEmpty ? nil : jobSearchTexts
        var continents: [String: Int] = [:]
        var cities: [String: (country: String, count: Int)] = [:]
        for (i, job) in jobs.enumerated()
        where q.matchesLiveFilters(job, cutoff: cutoff, searchText: texts?[i]) {
            for continent in job.continents { continents[continent, default: 0] += 1 }
            for place in job.places where !place.city.isEmpty {
                guard continentFilter.isEmpty
                        || continentFilter.contains(place.continent) else { continue }
                let existing = cities[place.city]
                cities[place.city] = (existing?.country ?? place.country,
                                      (existing?.count ?? 0) + 1)
            }
        }
        let tallies = PlaceTallies(
            continents: continents.map { (name: $0.key, count: $0.value) }
                .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count },
            cities: cities.map { (name: $0.key, country: $0.value.country, count: $0.value.count) }
                .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count })
        placeTalliesKey = key
        placeTalliesCache = tallies
        return tallies
    }

    /// `ScrapeQuery.searchText` for each of `jobs`, in the same order, so a
    /// keystroke is one substring check per posting rather than building and
    /// lowercasing every posting's text again. Only built once there's a search.
    ///
    /// Rebuilt whenever the results change. The in-place edits to `jobs` (isNew,
    /// firstSeen) don't touch anything searched, and the count check catches
    /// anything that slips by. The memo, by the fields the text is made from,
    /// means a rebuild only pays for postings it hasn't seen — a scrape changes
    /// the results once per board.
    @ObservationIgnored private var searchTextsVersion = -1
    @ObservationIgnored private var searchTexts: [String] = []
    @ObservationIgnored private var searchTextMemo: [String: String] = [:]

    private var jobSearchTexts: [String] {
        if searchTextsVersion != resultsVersion || searchTexts.count != jobs.count {
            var texts: [String] = []
            var memo: [String: String] = [:]
            texts.reserveCapacity(jobs.count)
            for job in jobs {
                // Places are parsed from location, so these four are everything
                // the search text reads.
                let id = "\(job.company)\u{1F}\(job.title)\u{1F}\(job.location)\u{1F}\(job.department)"
                let text = memo[id] ?? searchTextMemo[id] ?? ScrapeQuery.searchText(of: job)
                memo[id] = text
                texts.append(text)
            }
            searchTexts = texts
            searchTextMemo = memo
            searchTextsVersion = resultsVersion
        }
        return searchTexts
    }

    /// `Job.roleKey` by company and title. Working it out parses the title for
    /// places — most of a second across a full scrape, on every merge — and the
    /// answer never changes.
    @ObservationIgnored private var roleKeyMemo: [String: String] = [:]

    private func roleKey(of job: Job) -> String {
        let id = "\(job.company)\u{1F}\(job.title)"
        if let key = roleKeyMemo[id] { return key }
        let key = job.roleKey
        roleKeyMemo[id] = key
        return key
    }

    func toggleContinent(_ name: String) {
        if continentFilter.contains(name) {
            continentFilter.remove(name)
        } else {
            continentFilter.insert(name)
        }
        // A city that's no longer reachable shouldn't keep filtering silently.
        let reachable = Set(availableCities.map(\.name))
        cityFilter.formIntersection(reachable)
    }

    func toggleCity(_ name: String) {
        if cityFilter.contains(name) { cityFilter.remove(name) } else { cityFilter.insert(name) }
    }

    /// True while chosen cities are doing the filtering and the continents are
    /// only scoping which cities are on offer.
    var citiesOverrideContinents: Bool { !cityFilter.isEmpty }

    /// Whether anything beyond category + level is narrowing the list.
    var hasExtraFilters: Bool {
        tagFilter != nil || sinceDays != nil
            || newOnly || deep || appliedFilter.isFiltering || !excludedStacks.isEmpty || intakeFilter != nil
            || excludePhD
            || !search.isEmpty
            || !locationFilter.isEmpty
            || !continentFilter.isEmpty || !cityFilter.isEmpty
    }

    func clearFilters() {
        tagFilter = nil
        sinceDays = nil
        newOnly = false
        deep = false
        appliedFilter = .show
        excludedStacks = []
        intakeFilter = nil
        excludePhD = false
        search = ""
        locationFilter = ""
        continentFilter = []
        cityFilter = []
    }

    func resetAdvancedSettings() {
        sinceDays = nil
        intakeFilter = nil
        appliedFilter = .show
        excludedStacks = []
        excludePhD = false
        newOnly = false
        deep = false
        mergeRoles = true
    }

    // MARK: results

    private(set) var jobs: [Job] = []
    private(set) var failures: [ScrapeFailure] = []
    private(set) var isScraping = false
    private(set) var scanned = 0
    private(set) var total = 0

    /// Identifies the current scrape. Cancelling one clears `isScraping`
    /// immediately, but boards already waiting on the network still call back —
    /// and those callbacks were landing on the *next* run's counters, which is
    /// how the status bar came to read "102/53 boards". Results carrying a
    /// stale id are dropped.
    private var runID = 0
    private(set) var lastRun: Date?
    private(set) var newCount = 0
    var loadError: String?

    private var seen: [String: Sighting] = [:]
    private var task: Task<Void, Never>?

    /// Pay read from posting pages; see PayLookup. Loaded on first use.
    private var payCache: [String: PayLookup.Entry]?
    private var payTask: Task<Void, Never>?
    /// What a firm states for each kind of role, by country — for rows that
    /// state nothing themselves. Keyed by `payHintKey`; rebuilt with results.
    private(set) var payHints: [String: [String: [PayRange]]] = [:]

    // MARK: - Lists

    /// Which collection the table is showing.
    enum JobList: String, CaseIterable, Identifiable, Sendable {
        case results, favorite, applied, hidden

        var id: String { rawValue }

        var title: String {
            switch self {
            case .results: "All Roles"
            case .favorite: "Saved"
            case .applied: "Applied"
            case .hidden: "Hidden"
            }
        }

        var symbol: String {
            switch self {
            case .results: "list.bullet"
            case .favorite: "star"
            case .applied: "checkmark.seal"
            case .hidden: "eye.slash"
            }
        }

        var status: JobStatus? {
            switch self {
            case .results: nil
            case .favorite: .favorite
            case .applied: .applied
            case .hidden: .hidden
            }
        }

        /// The ones the sidebar offers. `.results` isn't a list you pick — it's
        /// the mode you're in when a category is selected.
        static var pickable: [JobList] { allCases.filter { $0.status != nil } }
    }

    var list: JobList = .results
    var showHidden = false
    /// What the results list does about roles you've already applied to.
    /// Results only — the Applied list is where they live either way.
    var appliedFilter: AppliedFilter = .show
    /// Stacks to leave out. Ticking one removes those roles; empty means keep
    /// everything.
    ///
    /// Exclusion rather than inclusion because that's the shape of the request:
    /// "not Python, not UI, anything else is fine" is one tick per unwanted
    /// stack. As an include list the same thing needed a tick on every stack you
    /// would accept *plus* one on "unspecified" — three ticks to express one
    /// exclusion, and unusable if you forgot the last one, since 87% of roles
    /// name no stack at all.
    var excludedStacks: Set<String> = []
    /// Which intake year to keep. Nil means every year.
    var intakeFilter: Int?
    /// Leave out roles that state a doctorate requirement. A title that also
    /// names a lower degree ("BSc/MSc/PhD") is kept — see `Job.wantsPhD`.
    var excludePhD = false
    /// Stage sections folded shut in the Applied list.
    var collapsedStages: Set<Stage> = []
    private(set) var tracked: [String: TrackedJob] = [:]

    func trackedEntry(for job: Job) -> TrackedJob? { tracked[job.key] }

    func isSaved(_ job: Job) -> Bool { tracked[job.key]?.saved == true }
    func isHidden(_ job: Job) -> Bool { tracked[job.key]?.hidden == true }
    func stage(of job: Job) -> Stage? { tracked[job.key]?.stage }
    func hasApplication(_ job: Job) -> Bool {
        tracked[job.key]?.hasApplication == true
    }

    /// Whether one of the three marks is set — what the row buttons and the
    /// context menu read. The switch lives on TrackedJob, so this and the list
    /// filter can't drift apart.
    func isSet(_ status: JobStatus, for job: Job) -> Bool {
        tracked[job.key]?.carries(status) ?? false
    }

    /// Counts rows as the list will show them, so a role saved across three
    /// offices reads as one saved role rather than three.
    func count(_ status: JobStatus) -> Int {
        jobs(with: status).count
    }

    /// Postings carrying one mark, newest first — or, for applications, by when
    /// they last moved, since that's what you came to the list to see.
    ///
    /// Built from the stored snapshots, not from the current scrape, so a role
    /// you've applied to is still here after the board takes it down.
    func jobs(with status: JobStatus) -> [Job] {
        let entries = tracked.values.filter { $0.carries(status) }
        let stored: [Job]
        if status == .applied {
            stored = entries
                .sorted { $0.lastActivity > $1.lastActivity }
                .map { Self.snapshot($0) }
        } else {
            stored = entries.map { Self.snapshot($0) }.sortedByRecency()
        }
        // The saved lists merge too, so a role saved once doesn't come back as
        // one row per office.
        return mergeRoles ? stored.mergedByRole() : stored
    }

    private static func snapshot(_ entry: TrackedJob) -> Job {
        var job = entry.job
        job.isNew = false
        job.variants = []          // rebuilt by the merge, never trusted from disk
        return job
    }

    // A scrape now keeps every category, so `jobs` runs to thousands of rows.
    // Filtering, merging and sorting that on every redraw — and the status bar
    // asks for it several times per pass — is far too much work to repeat.
    @ObservationIgnored private var visibleCacheKey = ""
    @ObservationIgnored private var visibleCache: [Job] = []
    private var resultsVersion = 0

    private var visibleKey: String {
        "\(resultsVersion)|\(list.rawValue)|\(showHidden)|\(appliedFilter.rawValue)|\(mergeRoles)|"
        + "\(excludedStacks.sorted().joined(separator: ","))|"
        + "\(intakeFilter.map(String.init) ?? "-")|\(excludePhD)|"
        + "\(selectedCategoryIDs.sorted().joined(separator: ","))|\(level.rawValue)|\(search)|"
        + "\(tagFilter ?? "-")|\(sinceDays.map(String.init) ?? "-")|"
        + "\(newOnly)|\(locationFilter)|"
        + "\(continentFilter.sorted().joined(separator: ","))|"
        + "\(cityFilter.sorted().joined(separator: ","))"
    }

    /// Rows actually shown, for whichever list is selected.
    var visibleJobs: [Job] {
        let key = visibleKey
        if key == visibleCacheKey { return visibleCache }
        let computed = computeVisibleJobs()
        visibleCacheKey = key
        visibleCache = computed
        return computed
    }

    private func computeVisibleJobs() -> [Job] {
        if let status = list.status {
            // A saved list honours the search box and nothing else: category,
            // level and date filters exist to narrow a scrape, and applying
            // them here would hide applications you're trying to track.
            let q = query
            heldHidden = 0; heldApplied = 0
            return jobs(with: status).filter { q.matchesSearch($0) }

        }

        // One pass. Measuring "rows the list would gain if this filter were off"
        // needed a second and third full filter+merge+sort, because the marks are
        // applied before the merge — and at "All levels" across every board that
        // tripled the cost of every filter change. The tally now comes out of the
        // same pass, counting postings, which is what the banner has always said.
        return resultRows(showHidden: showHidden, applied: appliedFilter)
    }

    /// The results list under a given pair of mark filters.
    ///
    /// The marks are applied *before* the merge, deliberately: hiding one office
    /// of a role posted in four should leave the other three, which dropping
    /// whole merged rows wouldn't.
    private func resultRows(showHidden: Bool, applied: AppliedFilter) -> [Job] {
        guard !selectedCategoryIDs.isEmpty else {
            heldHidden = 0; heldApplied = 0
            return []
        }
        let q = query
        let cutoff = q.cutoffDate
        // Built once, not per posting.
        let firms = applied == .firms ? appliedFirms : []
        let texts = q.search.isEmpty ? nil : jobSearchTexts    // unread without a search
        var hiddenHeld = 0, appliedHeld = 0
        let keptIndices = jobs.indices.filter { i in
            let job = jobs[i]
            guard matchesSelectedCategory(job) else { return false }
            guard level == .any || job.matchedLevels.contains(level.rawValue) else {
                return false
            }
            guard q.matchesLiveFilters(job, cutoff: cutoff, searchText: texts?[i]) else {
                return false
            }
            // A posting goes only if it names something you excluded. Naming
            // nothing can never exclude it, which is what keeps the majority.
            if !excludedStacks.isEmpty,
               !job.matchedStacks.isDisjoint(with: excludedStacks) {
                return false
            }
            // A posting that names no year is kept: most don't, and dropping them
            // would be the same mistake the stack filter started out making.
            if let wanted = intakeFilter, let year = job.intakeYear, year != wanted {
                return false
            }
            if excludePhD && job.wantsPhD { return false }
            let entry = tracked[job.key]
            if entry?.hidden == true {
                hiddenHeld += 1
                if !showHidden { return false }
            }
            switch applied {
            case .show:
                break
            case .roles:
                if entry?.hasApplication == true { appliedHeld += 1; return false }
            case .firms:
                if firms.contains(job.company) { appliedHeld += 1; return false }
            }
            return true
        }
        heldHidden = hiddenHeld
        heldApplied = appliedHeld
        let kept = keptIndices.map { jobs[$0] }
        // Merge after filtering, so a city filter leaves a merged row holding
        // only the locations you asked for — then sort, because merging picks a
        // new primary row and would otherwise scramble the order.
        let rows = mergeRoles
            ? kept.mergedByRole(roleKeys: kept.map(roleKey(of:)))
            : kept
        return rows.sortedByRecency()
    }

    /// The Applied list, split into one block per stage in pipeline order.
    ///
    /// Empty stages are left out — a section header for a stage you've never
    /// reached is noise, and the sections are how you fold the list down to the
    /// part you're actually waiting on.
    struct StageGroup: Identifiable, Sendable {
        let stage: Stage
        let jobs: [Job]
        var id: String { stage.rawValue }
    }

    var appliedGroups: [StageGroup] {
        let rows = visibleJobs
        var byStage: [Stage: [Job]] = [:]
        for job in rows {
            guard let stage = tracked[job.key]?.stage else { continue }
            byStage[stage, default: []].append(job)
        }
        return Stage.allCases.compactMap { stage in
            guard let jobs = byStage[stage] else { return nil }
            return StageGroup(stage: stage, jobs: jobs)
        }
    }

    /// Firms you have at least one application at. Cached against the tracking
    /// dictionary's size and version rather than rebuilt per posting, since the
    /// filter asks for it once per pass over tens of thousands of rows.
    private var appliedFirms: Set<String> {
        Set(tracked.values.lazy.filter(\.hasApplication).map { $0.job.company })
    }

    /// Categories that name a parent describe a stack, not a discipline: they're
    /// offered as a filter rather than as a place to navigate to.
    var stackCategories: [JobCategory] { categories.filter { $0.parent != nil } }
    var navCategories: [JobCategory] {
        categories.filter { $0.parent == nil && $0.name != "all" }
            + [JobCategory(name: "others",
                           description: "Jobs outside the named categories.",
                           include: [], exclude: [])]
    }

    private func matchesSelectedCategory(_ job: Job) -> Bool {
        if selectedCategoryIDs.contains("others"),
           job.matchedCategories.subtracting(["all"]).isEmpty { return true }
        return !job.matchedCategories.isDisjoint(with: selectedCategoryIDs)
    }

    /// Intake years present in the current results, newest first, so the menu only
    /// ever offers a year you could actually pick.
    var availableIntakes: [(year: Int, count: Int)] {
        guard !selectedCategoryIDs.isEmpty else { return [] }
        var tally: [Int: Int] = [:]
        for job in jobs where matchesSelectedCategory(job) {
            if let y = job.intakeYear { tally[y, default: 0] += 1 }
        }
        return tally.map { (year: $0.key, count: $0.value) }.sorted { $0.year > $1.year }
    }

    var intakeLabel: String { intakeFilter.map { "\($0) intake" } ?? "Any year" }

    func toggleStack(_ name: String) {
        if excludedStacks.contains(name) { excludedStacks.remove(name) }
        else { excludedStacks.insert(name) }
    }

    /// "All stacks" / "No Python" / "No Python +1" — the filter-row label, which
    /// states what's being left out rather than what's being kept.
    var stackLabel: String {
        guard !excludedStacks.isEmpty else {
            return excludePhD ? "No PhD" : "All stacks"
        }
        let names = excludedStacks.sorted()
        let short = { (n: String) -> String in
            self.categories.first { $0.name == n }?.shortName ?? n.capitalized
        }
        let extra = excludedStacks.count - 1 + (excludePhD ? 1 : 0)
        return extra == 0 ? "No \(short(names[0]))"
                          : "No \(short(names[0])) +\(extra)"
    }

    func isCollapsed(_ stage: Stage) -> Bool { collapsedStages.contains(stage) }

    func toggleCollapsed(_ stage: Stage) {
        if collapsedStages.contains(stage) {
            collapsedStages.remove(stage)
        } else {
            collapsedStages.insert(stage)
        }
    }

    /// How many results the hidden filter is currently holding back.
    /// Recomputed as filters change, so the badge always matches the list.
    var visibleNewCount: Int { visibleJobs.count { $0.isNew } }

    /// How many postings each mark filter is currently holding back, filled in
    /// by the same pass that builds the list so the numbers always agree with
    /// it. Two Ints rather than a dictionary: it's written on the filter path.
    @ObservationIgnored private var heldHidden = 0
    @ObservationIgnored private var heldApplied = 0

    var hiddenInResults: Int {
        guard list == .results else { return 0 }
        _ = visibleJobs                       // makes sure the tally is current
        return heldHidden
    }

    /// What "Hide applied" is keeping back, so the chip can say how many rather
    /// than leaving you to wonder whether it did anything.
    var appliedInResults: Int {
        guard list == .results else { return 0 }
        _ = visibleJobs
        return heldApplied
    }

    // MARK: - Changing status

    /// Applies an edit to every posting a row stands for.
    ///
    /// A merged row covers several postings; marking it has to mark all of them,
    /// or the ones folded in come back unmarked the moment merging is turned off.
    /// An entry with nothing left set is dropped rather than kept as a husk.
    private func edit(_ targets: [Job], _ change: (inout TrackedJob) -> Void) {
        guard !targets.isEmpty else { return }
        let today = Dates.today
        for job in targets {
            for (key, posting) in postings(of: job) {
                var entry = tracked[key]
                    ?? TrackedJob(job: posting, updated: today, lastSeen: today)
                change(&entry)
                entry.updated = today
                // To the second, so the phone and the Mac can tell whose copy of
                // this entry is newer. `updated` is a date and is compared with
                // milestone dates, so it cannot carry a time. See Sync.swift.
                entry.touched = Dates.instant
                entry.job = posting              // keep the snapshot current
                // Keep an unmarked entry as a timestamped tombstone. Removing
                // it locally lets the older saved copy on the phone win on
                // the next launch, so an unsaved role reappears indefinitely.
                tracked[key] = entry
            }
        }
        ConfigStore.saveTracked(tracked)
        resultsVersion += 1
        scheduleSync()
    }

    func setSaved(_ value: Bool, for targets: [Job]) {
        edit(targets) { $0.saved = value }
    }

    func setHidden(_ value: Bool, for targets: [Job]) {
        edit(targets) { $0.hidden = value }
    }

    /// Records a step, dated today unless a date is given. Recording the same
    /// step again just moves its date, so this doubles as "correct that".
    /// `repeating` records another occurrence instead of moving the existing one's
    /// date — a second online assessment rather than a correction to the first.
    func record(_ stage: Stage, on date: String? = nil, repeating: Bool = false,
                for targets: [Job]) {
        let when = date ?? Dates.today
        edit(targets) { $0.record(stage, on: when, repeating: repeating) }
    }

    /// Records that a sat step was actually sat — or unrecords it, with `on` nil.
    /// Keyed by the arrival date so a second OA doesn't overwrite the first.
    func markDone(_ stage: Stage, dated: String, on date: String?,
                  for targets: [Job]) {
        edit(targets) { entry in
            if let date { entry.markDone(stage, dated: dated, on: date) }
            else { entry.clearDone(stage, dated: dated) }
        }
    }

    func removeStage(_ stage: Stage, for targets: [Job]) {
        edit(targets) { $0.remove(stage) }
    }

    /// Throws away the whole application history. Kept separate from the marks
    /// because it's the one destructive edit here.
    func clearApplication(for targets: [Job]) {
        edit(targets) { $0.milestones = [] }
    }

    /// Drops every mark on a posting.
    func clearAll(for targets: [Job]) {
        edit(targets) {
            $0.saved = false; $0.hidden = false; $0.milestones = []
        }
    }

    /// Splits a row back into the individual postings it stands for.
    ///
    /// Each one is stored on its own, with its own location and link. Storing
    /// the merged row against every key instead made the Saved list show the
    /// same role several times over.
    private func postings(of job: Job) -> [(key: String, job: Job)] {
        var primary = job
        primary.variants = []
        var out = [(job.key, primary)]
        for variant in job.variants {
            var copy = job
            copy.variants = []
            copy.location = variant.location
            copy.url = variant.url
            copy.posted = variant.posted
            copy.places = LocationParser.parse(variant.location)
            out.append((variant.key, copy))
        }
        return out
    }

    /// Flips a mark off if it's already set, on otherwise.
    ///
    /// Turning `applied` off drops the whole history, which is the only way to
    /// undo the button that set it — so callers that might be discarding several
    /// steps ask first.
    func toggleStatus(_ status: JobStatus, for targets: [Job]) {
        let allSet = targets.allSatisfy { isSet(status, for: $0) }
        switch status {
        case .favorite: setSaved(!allSet, for: targets)
        case .hidden: setHidden(!allSet, for: targets)
        case .applied:
            if allSet { clearApplication(for: targets) }
            else { record(.applied, for: targets) }
        }
    }

    /// How many recorded steps toggling `applied` off would discard.
    func stepsAtRisk(_ targets: [Job]) -> Int {
        targets.reduce(0) { $0 + (tracked[$1.key]?.milestones.count ?? 0) }
    }

    func setNote(_ note: String, for job: Job) {
        guard var entry = tracked[job.key] else { return }
        entry.note = note
        tracked[job.key] = entry
        ConfigStore.saveTracked(tracked)
        resultsVersion += 1
    }

    /// Refresh snapshots and last-seen dates for anything a scrape just returned.
    private func refreshTracked(from results: [Job]) {
        guard !tracked.isEmpty else { return }
        let today = Job.dateFormatter.string(from: Date())
        var changed = false
        for job in results where tracked[job.key] != nil {
            var entry = tracked[job.key]!
            entry.job = job
            entry.lastSeen = today
            tracked[job.key] = entry
            changed = true
        }
        if changed {
            ConfigStore.saveTracked(tracked)
            resultsVersion += 1
        }
    }

    var firmsRepresented: Int { Set(visibleJobs.map(\.company)).count }

    // MARK: - Lifecycle

    private(set) var isLoaded = false

    /// Everything the config load produces, so it can be assembled off the
    /// main actor and handed back in one piece.
    private struct LoadedConfig: Sendable {
        var companies: [Company] = []
        var categories: [JobCategory] = []
        var seen: [String: Sighting] = [:]
        var tracked: [String: TrackedJob] = [:]
        var comment: [String]?
        var cache: ConfigStore.ResultCache?
        var error: String?
    }

    /// Set while the table is showing last run's results rather than fresh ones.
    private(set) var showingCache = false
    private(set) var cacheDate: Date?

    /// Reads config off the main thread.
    ///
    /// This used to run in `init`, which meant the very first `open()` happened
    /// before the window existed — and if macOS decided to ask the user whether
    /// the app may read that folder (anything under ~/Desktop or ~/Documents
    /// will), the process sat blocked on the prompt with nothing on screen.
    // MARK: - Remembering the user's choices

    /// The full board editor, now reachable only from the Scrape menu.
    var showBoardEditor = false

    #if canImport(SwiftUI)
    /// Checks GitHub for a newer release; see Updater. Apple-only: it swaps a
    /// running .app bundle, which is not a thing on the server.
    let updater = Updater()
    #endif
    var refreshOnLaunch = true
    var refreshIfOlderThanHours = 6

    /// A cheap value that changes whenever any persisted setting does, so the
    /// view can watch one thing instead of twenty.
    var settingsFingerprint: String {
        // Built in pieces rather than one literal: at a dozen interpolations in a
        // single array the type checker gives up.
        var parts: [String] = [selectedCategoryIDs.sorted().joined(separator: "|"), level.rawValue, list.rawValue]
        parts.append(tagFilter ?? "-")
        parts.append(locationFilter)
        parts.append(sinceDays.map(String.init) ?? "-")
        parts.append(continentFilter.sorted().joined(separator: ","))
        parts.append(cityFilter.sorted().joined(separator: ","))
        parts.append("\(newOnly)\(deep)\(mergeRoles)\(recordState)")
        parts.append("\(showHidden)\(appliedFilter.rawValue)")
        parts.append(excludedStacks.sorted().joined(separator: ","))
        parts.append(intakeFilter.map(String.init) ?? "-")
        parts.append("\(excludePhD)")
        parts.append(collapsedStages.map(\.rawValue).sorted().joined(separator: ","))
        parts.append("\(refreshOnLaunch)\(refreshIfOlderThanHours)")
        return parts.joined(separator: "|")
    }

    var currentSettings: AppSettings {
        AppSettings(categoryID: selectedCategoryID, categoryIDs: selectedCategoryIDs.sorted(), level: level.rawValue,
                    list: list.rawValue,
                    tagFilter: tagFilter, locationFilter: locationFilter,
                    sinceDays: sinceDays,
                    continents: continentFilter.sorted(),
                    cities: cityFilter.sorted(),
                    newOnly: newOnly, deep: deep, mergeRoles: mergeRoles,
                    recordState: recordState, showHidden: showHidden,
                    appliedFilter: appliedFilter.rawValue,
                    stacks: excludedStacks.sorted(),
                    intakeFilter: intakeFilter,
                    excludePhD: excludePhD,
                    collapsedStages: collapsedStages.map(\.rawValue).sorted(),
                    filtersUpdated: filtersTouched,
                    refreshOnLaunch: refreshOnLaunch,
                    refreshIfOlderThanHours: refreshIfOlderThanHours)
    }

    private func apply(_ s: AppSettings) {
        let valid = Set(navCategories.map(\.name))
        let selected = Set(s.categoryIDs ?? [s.categoryID]).intersection(valid)
        let legacyAll = s.categoryID == "all" || s.categoryIDs?.contains("all") == true
        selectedCategoryIDs = legacyAll ? valid
            : s.categoryID == "none" || s.categoryIDs?.isEmpty == true ? []
            : selected.isEmpty ? ["swe"] : selected
        level = Level(rawValue: s.level) ?? .intern
        list = JobList(rawValue: s.list) ?? .results
        tagFilter = s.tagFilter
        locationFilter = s.locationFilter
        sinceDays = s.sinceDays
        continentFilter = Set(s.continents)
        cityFilter = Set(s.cities)
        newOnly = s.newOnly
        deep = s.deep
        mergeRoles = s.mergeRoles
        recordState = s.recordState
        showHidden = s.showHidden
        appliedFilter = AppliedFilter(rawValue: s.appliedFilter) ?? .show
        excludedStacks = Set(s.stacks)
        intakeFilter = s.intakeFilter
        excludePhD = s.excludePhD
        collapsedStages = Set(s.collapsedStages.compactMap(Stage.init(rawValue:)))
        refreshOnLaunch = s.refreshOnLaunch
        refreshIfOlderThanHours = s.refreshIfOlderThanHours
        filtersTouched = s.filtersUpdated
    }

    private var settingsSaveTask: Task<Void, Never>?

    /// Coalesced, so dragging a slider or typing doesn't write per keystroke.
    func persistSettings() {
        guard isLoaded else { return }      // don't save the pre-load defaults
        // Stamped here because this is what every filter change already goes
        // through. The stamp is what decides whose filters the phone shows.
        filtersTouched = Dates.instant
        let snapshot = currentSettings
        settingsSaveTask?.cancel()
        settingsSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            snapshot.save()
        }
    }

    /// The filters that change *what gets fetched* rather than what's shown,
    /// so a change here has to go back to the boards.
    var refreshFingerprint: String {
        // Category and level are applied to what we already have, so they are
        // deliberately absent: only the set of boards and deep matching change
        // what has to be fetched.
        "\(selectedFirms.map(\.id).joined(separator: ","))|\(deep)"
    }

    private var refreshTask: Task<Void, Never>?

    /// Re-scrape shortly after a category/level/group change, coalescing the
    /// bursts you get from clicking along a segmented control.
    func scheduleRefresh() {
        guard isLoaded else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.scrape()
        }
    }

    /// Refresh on every launch when enabled. Cached rows are only a preview.
    var shouldRefreshOnLaunch: Bool { refreshOnLaunch }

    @ObservationIgnored private var didStartLaunchRefresh = false

    func refreshAfterLaunch() {
        guard isLoaded, !didStartLaunchRefresh else { return }
        didStartLaunchRefresh = true
        if shouldRefreshOnLaunch && !isScraping { scrape(full: true) }
    }

    /// How old the shown results are, for the status bar.
    var cacheAgeDescription: String? {
        guard let cacheDate else { return nil }
        let hours = Date().timeIntervalSince(cacheDate) / 3600
        if hours < 1 { return "updated just now" }
        if hours < 24 { return "updated \(Int(hours))h ago" }
        return "updated \(Int(hours / 24))d ago"
    }

    /// Set when the config read is taking long enough that something is
    /// probably blocking it — in practice, a macOS permission dialog.
    private(set) var loadStalled = false

    func reload() async {
        loadStalled = false
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !self.isLoaded else { return }
            self.loadStalled = true
        }
        defer { watchdog.cancel() }

        let loaded = await Task.detached(priority: .userInitiated) {
            ConfigStore.seedIfNeeded()
            // Load the gazetteer before anything parses a location.
            LocationParser.gazetteer = ConfigStore.loadGazetteer()
            do {
                let file = try ConfigStore.loadCompanies()
                return LoadedConfig(
                    companies: file.companies,
                    categories: try ConfigStore.loadCategories(),
                    seen: ConfigStore.loadSeen(),
                    tracked: ConfigStore.loadTracked(),
                    comment: file.comment,
                    cache: ConfigStore.loadCache())
            } catch {
                return LoadedConfig(error:
                    "Couldn't read config in \(ConfigStore.directory.path): "
                    + error.localizedDescription)
            }
        }.value

        companies = loaded.companies
        loadedCompanies = loaded.companies
        fileComment = loaded.comment
        rebuildFirmIndex()
        categories = loaded.categories
        seen = loaded.seen
        tracked = loaded.tracked
        loadError = loaded.error
        // The user's own choices win over whatever the cache happened to hold.
        let saved = AppSettings.load()
        apply(saved)

        // Cached postings carry every category and level; apply the current
        // selection locally while the launch refresh fetches fresh data.
        if let cache = loaded.cache, !cache.jobs.isEmpty {
            // Category rules can change between releases. The stable internal
            // id keeps saved filters working, but cached category tags need to
            // reflect the broader Research definition before a scrape finishes.
            let research = categories.first { $0.name == "quant-research" }
                .map { CategoryMatcher($0) }
            let software = categories.first { $0.name == "swe" }
                .map { CategoryMatcher($0) }
            // firstSeen isn't persisted (see Job.firstSeen), so restore it here or
            // every undated cached row would show "–" until the next scrape.
            jobs = await CachedJobClassifier.reclassify(cache.jobs, research: research,
                                                       software: software, deep: deep, seen: seen)
            showingCache = true
            cacheDate = cache.savedAt
        }
        applyPayCache()
        resultsVersion += 1
        isLoaded = true
        loadStalled = false
    }

    // MARK: - Company config

    /// Kept from the last load. Re-reading and decoding the whole file on every
    /// save just to recover the comment block made each checkbox click do a
    /// full parse of 147 entries before writing.
    private var fileComment: [String]?

    /// Exactly what was last read from `companies.json`.
    ///
    /// The window is not the only thing that writes that file — the CLI does,
    /// and so does anyone editing it by hand — and the app held its own copy in
    /// memory and wrote it back whole. An edit made on disk while the window was
    /// open was therefore reverted by the next checkbox click, silently, which
    /// is how a firm's keyword came to be dropped twice in one afternoon.
    /// Keeping the loaded copy is what makes "did *we* change this?" answerable.
    private var loadedCompanies: [Company] = []
    private var saveTask: Task<Void, Never>?

    /// Coalesced write. Clicking through the tree fires a burst of changes and
    /// only the last state matters, so the disk write leaves the click path.
    /// Pick up edits made outside the app — by the CLI, or by editing
    /// companies.json by hand — instead of overwriting them.
    ///
    /// The two tools share one file, which the README sells as a feature, but
    /// the app read it once at launch and wrote its own copy back on every
    /// toggle. Anything changed on disk in between was silently lost the next
    /// time you clicked something. Cheap to re-read, and the window becoming
    /// active is exactly when you've come back from the other tool.
    func reloadCompaniesIfChangedOnDisk() {
        guard isLoaded, !isScraping, saveTask == nil,
              let onDisk = try? ConfigStore.loadCompanies(),
              onDisk.companies != companies else { return }

        // A firm whose *board* changed — a new adapter, a corrected token —
        // has rows fetched from the old one. Enabling or disabling it doesn't
        // matter, but re-pointing it does, and the incremental scrape would
        // otherwise keep serving what the previous source returned.
        //
        // Compared as a set per firm, not one fingerprint per firm: a firm can
        // have several boards, and matching only the first would call every
        // other one re-pointed on every reload — a full refetch each time the
        // window came forward.
        func boards(_ list: [Company]) -> [String: Set<String>] {
            Dictionary(grouping: list, by: \.name)
                .mapValues { Set($0.map(\.boardFingerprint)) }
        }
        let before = boards(companies), after = boards(onDisk.companies)
        for (name, prints) in after where before[name] != prints {
            fetchedFirms.subtract(companies.filter { $0.name == name }.map(\.id))
            jobs.removeAll { $0.company == name }
        }
        companies = onDisk.companies
        loadedCompanies = onDisk.companies
        fileComment = onDisk.comment
        rebuildFirmIndex()
        resultsVersion += 1
    }

    /// This machine's roster, with anything changed on disk since it was read
    /// kept rather than overwritten.
    ///
    /// Per firm: if the file now differs from what we loaded, someone else
    /// edited it — and if *we* did not touch that firm, theirs wins. A firm
    /// edited on both sides keeps ours, because that is the click the user just
    /// made and it is the one they are looking at.
    private func merged() -> [Company] {
        guard let onDisk = try? ConfigStore.loadCompanies() else { return companies }
        let loaded = Dictionary(loadedCompanies.map { ($0.id, $0) },
                                uniquingKeysWith: { a, _ in a })
        let current = Dictionary(onDisk.companies.map { ($0.id, $0) },
                                 uniquingKeysWith: { a, _ in a })
        var out = companies.map { mine -> Company in
            guard let was = loaded[mine.id], let theirs = current[mine.id],
                  theirs != was, mine == was
            else { return mine }
            return theirs
        }
        // A firm added to the file while the window was open. Re-pointing an
        // existing one changes its id, so this catches that too.
        let known = Set(out.map(\.id))
        out += onDisk.companies.filter { !known.contains($0.id) && loaded[$0.id] == nil }
        return out
    }

    func saveCompanies() {
        rebuildFirmIndex()
        let snapshot = CompanyFile(comment: fileComment, companies: merged())
        companies = snapshot.companies
        loadedCompanies = snapshot.companies
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                try? ConfigStore.saveCompanies(snapshot)
            }.value
            // Cleared so "is a write pending?" is answerable. Left set, it
            // stayed truthy forever after the first save.
            self?.saveTask = nil
        }
    }

    /// Flush a *pending* write early — before a scrape, so what runs matches
    /// what's on disk.
    ///
    /// Only when something is actually queued. Writing unconditionally meant a
    /// long-running app would stamp its in-memory roster over any edit made to
    /// companies.json from outside it.
    func flushCompanies() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveTask = nil
        try? ConfigStore.saveCompanies(
            CompanyFile(comment: fileComment, companies: companies))
    }

    /// `original` is a `Company.ID`, not a name — a firm can have more than one
    /// board, and keying on the name would edit or delete both.
    func upsert(_ company: Company, replacing original: Company.ID?) {
        if let original, let i = companies.firstIndex(where: { $0.id == original }) {
            companies[i] = company
        } else {
            companies.append(company)
        }
        saveCompanies()
    }

    func delete(_ company: Company) {
        companies.removeAll { $0.id == company.id }
        saveCompanies()
    }

    /// Writes an explicit value rather than flipping.
    ///
    /// This used to be a `toggle()` driven by a Binding whose setter ignored the
    /// value it was handed — so a redundant write from SwiftUI silently flipped
    /// a board instead of doing nothing. The equality guard makes those writes
    /// the no-ops they should always have been.
    func setEnabled(_ value: Bool, for id: Company.ID) {
        guard let i = indexByID[id], i < companies.count,
              companies[i].enabled != value else { return }
        companies[i].enabled = value
        saveCompanies()
    }

    /// Bulk enable/disable. Unconfigured entries can only ever be turned off —
    /// switching on a board with no slug just buys a failure on every run.
    func setEnabled(_ value: Bool, for ids: some Collection<Company.ID>) {
        let wanted = Set(ids)
        var changed = false
        for i in companies.indices where wanted.contains(companies[i].id) {
            let target = value && companies[i].isConfigured
            if companies[i].enabled != target {
                companies[i].enabled = target
                changed = true
            }
        }
        if changed { saveCompanies() }
    }

    /// The selection as it was before the last preset, so a misclick that
    /// replaces a curated roster is one button away from being undone.
    private(set) var undoableSelection: [Company.ID: Bool]?

    func snapshotSelection() {
        undoableSelection = Dictionary(companies.map { ($0.id, $0.enabled) },
                                       uniquingKeysWith: { a, _ in a })
    }

    func undoSelectionChange() {
        guard let snapshot = undoableSelection else { return }
        for i in companies.indices {
            if let was = snapshot[companies[i].id] { companies[i].enabled = was }
        }
        undoableSelection = nil
        saveCompanies()
        rebuildFirmIndex()
        resultsVersion += 1
    }

    /// "I'm not interested in this firm" straight from a job row: switches the
    /// board off and drops its rows from the current results, so the decision
    /// takes effect without waiting for a re-scrape.
    func dismissCompany(named name: String) {
        setEnabled(false, for: [name])
        jobs.removeAll { $0.company == name }
        for (key, entry) in tracked where entry.job.company == name
            && entry.hidden && !entry.saved && !entry.hasApplication {
            tracked.removeValue(forKey: key)
        }
        ConfigStore.saveTracked(tracked)
        resultsVersion += 1
    }

    func isDelisted(_ job: Job) -> Bool { tracked[job.key]?.isDelisted ?? false }

    // MARK: - The firm tree

    struct FirmTierNode: Identifiable, Sendable {
        let segment: String
        let ids: [Company.ID]
        let usable: Int              // how many are actually configured
        var id: String { segment }
    }

    struct FirmGroupNode: Identifiable, Sendable {
        let group: String
        let tiers: [FirmTierNode]
        let ids: [Company.ID]
        let usable: Int
        var id: String { group }
    }

    /// Precomputed once per structural change.
    ///
    /// The tree used to filter and sort all 147 firms inside every row body —
    /// a few dozen full scans per redraw, on every click.
    private(set) var firmTree: [FirmGroupNode] = []
    private var indexByID: [Company.ID: Int] = [:]

    func rebuildFirmIndex() {
        // `uniqueKeysWithValues` traps on a collision, and companies.json is a
        // file people hand-edit — two byte-identical entries shouldn't be able
        // to kill the app on launch. First one wins.
        indexByID = Dictionary(
            companies.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first })

        firmTree = Self.groups.map { group in
            let members = companies
                .filter { $0.tags.contains(group) }
                // displayName, not name: Swift's sort isn't stable, so two
                // boards of the same firm would swap places between rebuilds.
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                            == .orderedAscending }
            // A deliberate order — tiers ascending, big tech most-wanted
            // first. Sorting by size put "Tier 2" above "Tier 1".
            let order = ["Tier 1", "Tier 2", "Tier 3",
                         "FAANG+", "Frontier AI", "Startups"]
            let segments = Dictionary(grouping: members, by: \.segment)
                .sorted {
                    let a = order.firstIndex(of: $0.key) ?? Int.max
                    let b = order.firstIndex(of: $1.key) ?? Int.max
                    return a == b ? $0.key < $1.key : a < b
                }
            let tiers = segments.map { name, firms in
                FirmTierNode(segment: name, ids: firms.map(\.id),
                             usable: firms.count { $0.isConfigured })
            }
            return FirmGroupNode(group: group, tiers: tiers,
                                 ids: members.map(\.id),
                                 usable: members.count { $0.isConfigured })
        }
    }

    func company(_ id: Company.ID) -> Company? {
        guard let i = indexByID[id], i < companies.count else { return nil }
        return companies[i]
    }

    func enabledCount(_ ids: [Company.ID]) -> Int {
        ids.count { company($0)?.enabled == true }
    }

    /// Checkbox state for a whole branch: off, mixed, or on.
    enum Checked { case off, mixed, on }

    func checkState(_ ids: [Company.ID], usable: Int) -> Checked {
        guard usable > 0 else { return .off }
        let on = enabledCount(ids)
        if on == 0 { return .off }
        return on >= usable ? .on : .mixed
    }

    /// Flip a whole branch. Anything already fully on gets turned off.
    func toggleBranch(_ ids: [Company.ID], usable: Int) {
        setEnabled(checkState(ids, usable: usable) != .on, for: ids)
    }

    func ids(inGroup group: String?) -> [Company.ID] {
        companies.filter { group == nil || $0.tags.contains(group!) }.map(\.id)
    }

    /// The firms a scrape would actually hit, honouring enabled + both filters.
    var selectedFirms: [Company] {
        companies.filter { c in
            guard c.enabled, c.isConfigured else { return false }
            if let tagFilter, !c.tags.contains(tagFilter) { return false }
            return true
        }
    }

    // MARK: - Scraping

    /// Which *boards* the rows on screen came from, and whether they were
    /// fetched with deep matching. Lets a selection change fetch only the
    /// difference. Keyed by `Company.ID` rather than name, so switching on a
    /// firm's second board doesn't count as already visited because its first
    /// one was.
    private var fetchedFirms: Set<Company.ID> = []

    /// Firms this run asked for, so the ones still outstanding can be named.
    ///
    /// "80 of 81 boards" for four minutes reads as a hang. It is one board —
    /// Meta, which costs a request per posting — and saying so is the whole
    /// difference between waiting and wondering.
    private var requestedFirms: [Company] = []

    /// The boards still to answer, once few enough to be worth naming.
    var outstandingBoards: [String] {
        let left = requestedFirms.filter { !fetchedFirms.contains($0.id) }
        guard isScraping, !left.isEmpty, left.count <= 3 else { return [] }
        return left.map(\.name).uniqued()
    }
    private var fetchedDeep = false

    /// `full` forces every selected board to be refetched — what ⌘R means.
    /// Otherwise only boards we have no rows for are visited, so adding one
    /// firm to a selection of a hundred costs one request, not a hundred.
    func scrape(full: Bool = false) {
        let selected = selectedFirms
        guard !selected.isEmpty else { return }
        // Loading config also triggers the view's debounced filter observer.
        // Do not restart the launch refresh when it requests the same boards.
        if !full, isScraping, deep == fetchedDeep,
           Set(selected.map(\.id)) == fetchedFirms.union(requestedFirms.map(\.id)) {
            return
        }

        // Deep matching changes what each board returns, so it invalidates
        // everything; otherwise keep what we have and fetch the difference.
        let reusable = !full && deep == fetchedDeep && !showingCache
        let keep = reusable ? fetchedFirms.intersection(selected.map(\.id)) : []
        let firms = selected.filter { !keep.contains($0.id) }

        // Rows from firms that just left the selection shouldn't linger. Names,
        // not ids: a posting only knows which firm it came from, not which of
        // that firm's boards.
        if reusable {
            let wanted = Set(selected.map(\.name))
            let before = jobs.count
            jobs.removeAll { !wanted.contains($0.company) }
            if jobs.count != before { resultsVersion += 1 }
        }

        guard !firms.isEmpty else {
            // Everything on screen already covers the selection — nothing to
            // fetch, so just let the table re-filter.
            fetchedFirms = keep
            resultsVersion += 1
            return
        }

        // A selection change while a run is in flight supersedes it rather than
        // being dropped, which used to leave the results not matching the
        // controls until you pressed ⌘R. Stale callbacks are ignored by runID.
        if isScraping { task?.cancel() }

        flushCompanies()
        // Each sub-category is handed its parent, so "cpp" means the SWE roles
        // that are C++ rather than anything C++.
        let byName = Dictionary(categories.map { ($0.name, $0) },
                                uniquingKeysWith: { a, _ in a })
        let today = Dates.today
        // Keep "all" as an internal matcher so uncategorized postings remain
        // available when the user clears the Categories menu.
        let matchers = categories.filter { $0.parent == nil }.map {
            CategoryMatcher($0, parent: $0.parent.flatMap { byName[$0] })
        }
        // Stack matchers are ungated on purpose: "does this posting mention C++"
        // is worth answering in any category, and the parent only records which
        // discipline the stack belongs to.
        let stackMatchers = stackCategories.map { CategoryMatcher($0) }
        let q = query
        let known = seen

        // Cached rows stay on screen until the first board answers, so the
        // table never blinks to empty on a refresh.
        let replaceResults = keep.isEmpty
        if replaceResults && !jobs.isEmpty { showingCache = true }
        failures = []
        runID += 1
        let run = runID
        scanned = 0
        total = firms.count
        newCount = 0
        isScraping = true
        replacingCache = replaceResults
        scrapedKeys = []
        scrapedCompanies = []
        fetchedDeep = q.deep
        fetchedFirms = keep
        requestedFirms = firms

        task = Task { [weak self] in
            guard let self else { return }
            // Rows land as each board answers, so the table fills in rather than
            // sitting blank behind a spinner.
            await self.runBoards(firms, q.deep) { result in
                // Tag every posting with the categories and levels it matches,
                // then keep anything that landed in at least one category. That
                // makes switching category or level a filter, not a re-fetch.
                let kept = await JobTagger.tag(result.jobs, matchers: matchers,
                                               stackMatchers: stackMatchers,
                                               deep: q.deep, seen: known, today: today)
                // Every key the board returned, before the category filter —
                // that's what "is this posting still listed?" has to be judged
                // against, or a swe-only run would call every quant role dead.
                let allKeys = result.jobs.map(\.key)
                await self.ingest(result, keeping: kept, allKeys: allKeys, run: run)
            }
            self.finishScrape(run: run)
        }
    }

    private var replacingCache = false
    private var scrapedKeys: Set<String> = []
    private var scrapedCompanies: Set<String> = []

    private func ingest(_ result: BoardResult, keeping batch: [Job],
                        allKeys: [String], run: Int) {
        guard run == runID else { return }      // a superseded scrape reporting in
        // First board home: swap the cached rows out for live ones.
        if replacingCache && result.failure == nil {
            replacingCache = false
            showingCache = false
            jobs = []
        }
        scanned += 1
        // Counted either way: a board that failed has been visited, and
        // retrying it on every filter tweak would make the app crawl. ⌘R
        // refetches everything.
        fetchedFirms.insert(result.company.id)
        if let reason = result.failure {
            failures.append(ScrapeFailure(company: result.company.displayName,
                                          reason: reason))
        } else {
            scrapedCompanies.insert(result.company.name)
            scrapedKeys.formUnion(allKeys)
        }
        // Pay read from posting pages goes straight back on, so a refresh
        // doesn't blank the column until it has finished.
        if payCache == nil { payCache = ConfigStore.loadPayCache() }
        jobs.append(contentsOf: batch.map { job in
            guard job.pay == nil, let found = payCache?[job.url]?.pay, !found.isEmpty else { return job }
            var job = job
            job.pay = found
            return job
        })
        resultsVersion += 1
    }

    private func finishScrape(run: Int) {
        guard run == runID else { return }
        if replacingCache {          // every board failed; keep what we had
            replacingCache = false
        } else {
            showingCache = false
        }
        jobs = jobs.deduplicated().sortedByRecency()
        resultsVersion += 1
        // Count what the table shows, not the whole cache — now that a scrape
        // keeps every category, the raw figure was in the thousands.
        newCount = visibleJobs.filter(\.isNew).count
        isScraping = false
        // A failed run must not make the old cache look freshly fetched.
        guard !scrapedCompanies.isEmpty else { return }
        lastRun = Date()
        cacheDate = lastRun
        if recordState { recordSeen(jobs) }
        refreshTracked(from: jobs)
        reconcileTracked()

        applyPayCache()
        ConfigStore.saveCache(ConfigStore.ResultCache(
            savedAt: Date(),
            category: selectedCategoryID,
            level: level.rawValue,
            jobs: jobs))
        scrapedKeys = []
        scrapedCompanies = []
        lookUpPay()
    }

    // MARK: - Pay from posting pages

    /// Puts pay already read from posting pages back on the rows a refresh
    /// just rebuilt from board lists, which never carry it.
    private func applyPayCache() {
        if payCache == nil { payCache = ConfigStore.loadPayCache() }
        if filings == nil { filings = ConfigStore.loadFilings() }
        guard let cache = payCache else { return }
        var changed = false
        for i in jobs.indices where jobs[i].pay == nil {
            if let found = cache[jobs[i].url]?.pay, !found.isEmpty {
                jobs[i].pay = found
                changed = true
            }
        }
        rebuildPayHints()
        if changed { resultsVersion += 1 }
    }

    /// Reads, in the background, the pay of the postings whose page states it
    /// and whose list entry didn't. Four at a time; each row fills in as its
    /// answer lands.
    private func lookUpPay() {
        #if canImport(AppKit)
        let today = Job.dateFormatter.string(from: Date())
        let todo = PayLookup.candidates(jobs, cache: payCache ?? [:], today: today)
        guard !todo.isEmpty else { return }
        let firms = Dictionary(companies.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        payTask?.cancel()
        payTask = Task { [weak self] in
            var queue = todo[...]
            await withTaskGroup(of: (String, [PayRange]?).self) { group in
                func next() {
                    guard let job = queue.popFirst() else { return }
                    let firm = firms[job.company]
                    group.addTask { (job.url, await PayLookup.fetch(job, company: firm)) }
                }
                for _ in 0..<4 { next() }
                while let (url, pay) = await group.next() {
                    if let pay { self?.recordPay(pay, for: url, today: today) }
                    if !Task.isCancelled { next() }
                }
            }
            self?.finishPayLookup()
        }
        #endif
    }

    private func recordPay(_ pay: [PayRange], for url: String, today: String) {
        payCache?[url] = PayLookup.Entry(checked: today, pay: pay)
        guard !pay.isEmpty else { return }
        for i in jobs.indices where jobs[i].url == url && jobs[i].pay == nil {
            jobs[i].pay = pay
        }
        resultsVersion += 1
    }

    private func finishPayLookup() {
        guard let cache = payCache else { return }
        ConfigStore.savePayCache(cache)
        rebuildPayHints()
        resultsVersion += 1
        ConfigStore.saveCache(ConfigStore.ResultCache(
            savedAt: cacheDate ?? Date(),
            category: selectedCategoryID,
            level: level.rawValue,
            jobs: jobs))
    }

    // MARK: - Pay hints for rows that state none

    /// One kind of role at one firm and level: "Jump Trading|software|intern".
    /// By kind rather than exact title — "Software Engineer Intern" and
    /// "Software Engineering Internship (C++)" pay alike, and matching titles
    /// exactly left most rows without a hint.
    nonisolated static func payHintKey(_ job: Job) -> String {
        "\(job.company)|\(LevelsFYI.role(of: job))|\(job.level)"
    }

    /// Most postings outside the US state nothing, and some firms state pay
    /// nowhere in the US either. The nearest real figure is what the same firm
    /// states for the same kind of role elsewhere — shown as that, with the
    /// country it comes from, never as this posting's own.
    private func rebuildPayHints() {
        var hints: [String: [String: [PayRange]]] = [:]
        for job in jobs {
            guard let pay = job.pay, !pay.isEmpty else { continue }
            let key = Self.payHintKey(job)
            for country in Set(job.places.map(\.country)) where !country.isEmpty {
                if hints[key]?[country] == nil { hints[key, default: [:]][country] = pay }
            }
        }
        payHints = hints
    }

    /// H-1B filings, loaded with the pay cache; see Filings.
    private var filings: Filings?

    /// What a row stating no pay shows instead, dimmed and labelled.
    enum PayFallback: Equatable {
        /// What the firm states for the same kind of role in another country.
        case sibling(country: String, pay: [PayRange])
        /// What the firm filed for the same kind of role with the Department of Labor.
        case filings(Filings.Estimate)
    }

    /// Filings first for a full-time US row — the firm's own figure for that
    /// city. Elsewhere a sibling posting's stated pay comes first, being pay for
    /// this kind of posting rather than a visa filing, and the firm's US filings
    /// are the last resort.
    func payFallback(for job: Job) -> PayFallback? {
        guard job.allPay.isEmpty else { return nil }
        let filed = (filings ?? .empty).estimate(for: job)
        let inUS = job.places.contains { $0.country == "US" }
        if inUS, let filed, filed.place != "the US" { return .filings(filed) }
        if let hint = payHint(for: job) { return .sibling(country: hint.country, pay: hint.pay) }
        return filed.map(PayFallback.filings)
    }

    /// For a row stating no pay at any of its locations: the same kind of role
    /// at this firm, from the row's own country if a sibling posting there
    /// states pay, else the US, else wherever one does.
    func payHint(for job: Job) -> (country: String, pay: [PayRange])? {
        guard job.allPay.isEmpty, let byCountry = payHints[Self.payHintKey(job)] else { return nil }
        for country in job.places.map(\.country) + ["US"] {
            if let pay = byCountry[country] { return (country, pay) }
        }
        return byCountry.sorted { $0.key < $1.key }.first.map { ($0.key, $0.value) }
    }

    /// Works out which saved postings have gone from the boards.
    ///
    /// Only firms that actually answered this run are judged — a board that
    /// was off or failed says nothing about whether its roles still exist.
    private func reconcileTracked() {
        guard !tracked.isEmpty, !scrapedCompanies.isEmpty else { return }
        var changed = false

        for (key, entry) in tracked {
            if entry.isEmpty { continue } // tombstones are not visible postings
            guard scrapedCompanies.contains(entry.job.company) else { continue }
            let stillListed = scrapedKeys.contains(key)

            if stillListed {
                if tracked[key]?.isDelisted == true {
                    tracked[key]?.isDelisted = false      // it came back
                    changed = true
                }
            } else if !entry.isDelisted {
                // Nothing is deleted here any more. This used to drop a hidden
                // posting once the board stopped listing it, on the grounds that
                // it was just noise — but hiding something is a decision, and the
                // pass ran on every launch, so a run that didn't happen to return
                // a posting quietly threw that decision away. 23 hidden roles went
                // that way, and restoring them was futile until this changed: the
                // next launch scraped and deleted them again.
                //
                // They're flagged instead, like saved and applied ones, and only
                // ever surface in the Hidden list.
                tracked[key]?.isDelisted = true
                changed = true
            }
        }
        if changed {
            ConfigStore.saveTracked(tracked)
            resultsVersion += 1
        }
    }

    func cancel() {
        runID += 1 // Ignore callbacks and completion from the cancelled run.
        task?.cancel()
        task = nil
        isScraping = false
    }

    private func recordSeen(_ jobs: [Job]) {
        let today = Job.dateFormatter.string(from: Date())
        for j in jobs {
            // Still listed today, whether or not this is the first time.
            // Nothing reads the last date in the app; it is what lets the
            // scheduled fetch drop postings that are long gone.
            if var s = seen[j.key] {
                guard s.last != today else { continue }
                s.last = today
                seen[j.key] = s
            } else {
                seen[j.key] = Sighting(first: Sighting.firstSeen(of: j, in: seen) ?? today,
                                       last: today)
            }
        }
        ConfigStore.saveSeen(seen)
    }

    /// Folds the scheduled fetch's ledger into the local one, so a posting
    /// carries the date it was first advertised rather than the date this
    /// particular machine happened to notice it. See `SharedLedger`.
    /// Newer H-1B figures from the repository, if a quarter has landed since.
    func refreshFilings() async {
        let current = (filings ?? ConfigStore.loadFilings()).latestBegin
        guard await ConfigStore.refreshFilings(newerThan: current) else { return }
        filings = ConfigStore.loadFilings()
        resultsVersion += 1
    }

    func mergeSharedLedger() async {
        let incoming = await SharedLedger.fetch()
        guard !incoming.isEmpty else { return }
        guard SharedLedger.merge(incoming, into: &seen) > 0 else { return }
        ConfigStore.saveSeen(seen)
        for i in jobs.indices where jobs[i].posted.isEmpty {
            jobs[i].firstSeen = Sighting.firstSeen(of: jobs[i], in: seen) ?? jobs[i].firstSeen
        }
        resultsVersion += 1
    }

    // MARK: - Marks and filters, shared with the phone

    /// Set when the last sync failed, so the window can say so rather than
    /// looking like it worked.
    var syncError: String?
    /// When the filters last changed here. Compared against the phone's stamp.
    var filtersTouched = ""

    private var syncTask: Task<Void, Never>?

    /// Coalesced, because working through a list of roles is a burst of edits
    /// and only the state after the last one matters.
    func scheduleSync() {
        guard isLoaded, ConfigStore.loadSync()?.isOn == true else { return }
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.syncMarks()
        }
    }

    /// Trades marks and filters with the deployed page. See Sync.swift.
    ///
    /// Pull, merge, push — in that order, and the push carries everything this
    /// machine knows rather than only what changed, because the server merges
    /// and the alternative is remembering what has already been sent.
    func syncMarks() async {
        guard let cfg = ConfigStore.loadSync(), cfg.isOn else { return }
        do {
            let remote = try await StateSync.pull(cfg)
            // Nothing has ever set filters. Stamp this machine's so the first
            // sync seeds them rather than pushing an empty timestamp that can
            // never win — an install from before this existed has no stamp, and
            // without this its filters would stay invisible on the phone
            // forever. Only when the store is empty: after that the timestamps
            // decide, and the phone can take over.
            if remote.filters == nil, filtersTouched.isEmpty {
                filtersTouched = Dates.instant
            }
            merge(remote)
            _ = try await StateSync.push(
                SyncDoc(tracked: tracked.mapValues(SyncMarks.init),
                        filters: outgoingFilters(),
                        filtersUpdated: filtersTouched),
                to: cfg)
            syncError = nil
        } catch {
            syncError = (error as? FetchError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    /// Folds in marks from the store without sending anything back.
    ///
    /// For the page builder, which runs on a throwaway runner: it has no
    /// .tracked.json of its own — that file is private and never leaves the Mac
    /// — so this is the only way an application reaches the page it is supposed
    /// to appear on. Filters are dropped deliberately: what the page is built
    /// with is not whatever one client last chose to look at.
    func absorbMarks(_ doc: SyncDoc) {
        var marksOnly = doc
        marksOnly.filters = nil
        marksOnly.filtersUpdated = nil
        merge(marksOnly)
    }

    /// Folds the phone's document into this machine's, newest edit winning per
    /// posting and milestones unioned either way.
    private func merge(_ doc: SyncDoc) {
        var byKey: [String: Job]?          // built only if an unknown key turns up
        var changed = false

        for (key, incoming) in doc.tracked {
            if var mine = tracked[key] {
                let steps = unionMilestones(mine.milestones, incoming.steps)
                let takeTheirs = incoming.updated > mine.syncStamp
                if takeTheirs { mine = incoming.applied(to: mine) }
                if takeTheirs || steps != mine.milestones {
                    mine.milestones = steps
                    // Retain remote clears too: they must beat older marks
                    // arriving from another client on a later sync.
                    tracked[key] = mine
                    changed = true
                }
                continue
            }
            // Marked elsewhere and never seen here. An entry needs a posting to
            // hang off: this run's results first, and otherwise the snapshot the
            // other client sent with it. Only when there is neither is it left on
            // the server for a run that does return it — inventing a posting from
            // a bare URL is still not worth doing.
            if byKey == nil {
                byKey = Dictionary(jobs.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            }
            guard let job = byKey?[key] ?? incoming.job else { continue }
            let entry = TrackedJob(job: job, updated: Dates.today,
                                   lastSeen: Dates.today,
                                   saved: incoming.saved, hidden: incoming.hidden,
                                   milestones: incoming.steps, note: incoming.note,
                                   touched: incoming.updated)
            guard !entry.isEmpty else { continue }
            tracked[key] = entry
            changed = true
        }

        if let filters = doc.filters,
           let stamp = doc.filtersUpdated, stamp > filtersTouched {
            applyIncoming(filters)
            filtersTouched = stamp
            changed = true
        }
        if changed {
            ConfigStore.saveTracked(tracked)
            resultsVersion += 1
        }
    }

    /// The filters, in the ids the page's controls use.
    ///
    /// Only the ones that mean the same thing on both sides. The page's firm and
    /// sort pickers have no equivalent here — the app narrows firms in the Firms
    /// picker and sorts by clicking a column — and syncing them by guesswork
    /// would move the window's state for no reason.
    private func outgoingFilters() -> [String: String] {
        [
            "q": search,
            "f-cat": selectedCategoryIDs.sorted().joined(separator: "|"),
            "f-level": level.rawValue,
            "f-days": sinceDays.map(String.init) ?? "",
            "f-year": intakeFilter.map(String.init) ?? "",
            // Joined, not just the first: these are sets here and one <select>
            // there, and sending only the first quietly dropped the rest on the
            // way back. The page matches any of them.
            "f-region": continentFilter.sorted().joined(separator: "|"),
            "f-city": cityFilter.sorted().joined(separator: "|"),
            "f-stack": excludedStacks.sorted().joined(separator: "|"),
            "f-phd": excludePhD ? "1" : "",
            "f-applied": appliedFilter == .show ? "" : appliedFilter.rawValue,
            "tab": Self.pageTab[list] ?? "all",
            "f-merge": mergeRoles ? "1" : "",
        ]
    }

    /// The lists have different names on each side — "results" and "favorite"
    /// here, "all" and "saved" there — and sending the raw value meant the page
    /// silently ignored a tab it had never heard of.
    private static let pageTab: [JobList: String] = [
        .results: "all", .favorite: "saved", .applied: "applied", .hidden: "hidden",
    ]

    private func applyIncoming(_ f: [String: String]) {
        if let v = f["q"] { search = v }
        if let v = f["f-cat"] {
            let names = Set(v.split(separator: "|").map(String.init))
            let valid = names.intersection(navCategories.map(\.name))
            selectedCategoryIDs = valid
        }
        if let v = f["f-level"], let l = Level(rawValue: v) { level = l }
        if let v = f["f-days"] { sinceDays = Int(v) }
        if let v = f["f-year"] { intakeFilter = Int(v) }
        // A set here, one pipe-joined value there. An empty choice means no
        // filter rather than an empty set, which would match nothing.
        func set(_ v: String) -> Set<String> {
            v.isEmpty ? [] : Set(v.split(separator: "|").map(String.init))
        }
        if let v = f["f-region"] { continentFilter = set(v) }
        if let v = f["f-city"] { cityFilter = set(v) }
        if let v = f["f-stack"] { excludedStacks = set(v) }
        if let v = f["f-phd"] { excludePhD = v == "1" }
        if let v = f["f-applied"] {
            appliedFilter = v.isEmpty ? .show : (AppliedFilter(rawValue: v) ?? .show)
        }
        if let v = f["f-merge"] { mergeRoles = v == "1" }
        if let v = f["tab"],
           let l = Self.pageTab.first(where: { $0.value == v })?.key { list = l }
    }

    /// Forgets postings last listed more than `days` ago. Only for the
    /// scheduled fetch, which sees every board on every run — see
    /// `SharedLedger.pruned`.
    func pruneSeen(days: Int) {
        seen = SharedLedger.pruned(seen, days: days)
        ConfigStore.saveSeen(seen)
    }

    /// Forget every posting we've shown before, so everything reads as new again.
    func resetSeen() {
        seen = [:]
        ConfigStore.saveSeen(seen)
        for i in jobs.indices { jobs[i].isNew = true }
        newCount = jobs.count
    }

    // MARK: - Verify

    struct VerifyResult: Identifiable, Sendable {
        var company: String
        var ats: ATS
        var identifier: String
        var count: Int
        var failure: String?
        var id: String { company }
        var ok: Bool { failure == nil }
    }

    private(set) var verifyResults: [VerifyResult] = []
    private(set) var isVerifying = false

    func verify(includeDisabled: Bool) {
        guard !isVerifying else { return }
        let firms = includeDisabled
            ? companies.filter(\.isConfigured)
            : companies.filter { $0.enabled && $0.isConfigured }

        verifyResults = []
        isVerifying = true

        Task { [weak self] in
            guard let self else { return }
            await Scraper.run(firms, deep: false) { result in
                await self.record(VerifyResult(
                    company: result.company.name,
                    ats: result.company.ats,
                    identifier: result.company.identifier,
                    count: result.jobs.count,
                    failure: result.failure))
            }
            self.finishVerify()
        }
    }

    private func record(_ result: VerifyResult) {
        verifyResults.append(result)
    }

    private func finishVerify() {
        // Broken boards first — those are the ones worth acting on.
        verifyResults.sort { a, b in a.ok == b.ok ? a.company < b.company : !a.ok }
        isVerifying = false
    }

    // MARK: - Export

    enum ExportFormat: String, CaseIterable, Identifiable {
        case csv, json, md
        var id: String { rawValue }
        var label: String {
            switch self {
            case .csv: "CSV"
            case .json: "JSON"
            case .md: "Markdown"
            }
        }
    }

    func exportText(_ format: ExportFormat) -> String {
        let rows = visibleJobs
        switch format {
        case .csv:
            var out = "company,title,location,level,posted,department,url\n"
            for r in rows {
                let cells = [r.company, r.title, r.location, r.level,
                             r.posted, r.department, r.url]
                out += cells.map(csvCell).joined(separator: ",") + "\n"
            }
            return out

        case .json:
            let payload = rows.map { r -> [String: String] in
                ["company": r.company, "title": r.title, "location": r.location,
                 "level": r.level, "posted": r.posted, "department": r.department,
                 "url": r.url]
            }
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? enc.encode(payload) else { return "[]" }
            return String(decoding: data, as: UTF8.self)

        case .md:
            var out = "| Company | Role | Location | Level | Posted | Link |\n"
            out += "|---|---|---|---|---|---|\n"
            for r in rows {
                let title = r.title.replacingOccurrences(of: "|", with: "\\|")
                out += "| \(r.company) | \(title) | \(r.location) | "
                out += "\(r.level) | \(r.posted) | [apply](\(r.url)) |\n"
            }
            return out
        }
    }

    private func csvCell(_ s: String) -> String {
        guard s.contains(",") || s.contains("\"") || s.contains("\n") else { return s }
        return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}
