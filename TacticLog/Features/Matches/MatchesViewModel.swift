import Foundation

/// Filter state and loaded fixtures for the Matches tab.
///
/// Request lifecycle: every request is bound to the query identity (the
/// selected local calendar day) that spawned it. SwiftUI drives loads through
/// `.task(id: queryIdentity)`, which cancels the previous task the moment the
/// identity changes; `load()` additionally stamps a generation counter and
/// re-checks both after every suspension point, so an outdated or cancelled
/// response can never touch the screen state — no more alternating cards /
/// error for one selected date, no fixtures of one day rendered under another.
@MainActor
@Observable
final class MatchesViewModel {
    enum StatusFilter: String, CaseIterable, Identifiable {
        case upcoming = "Upcoming"
        case live = "Live"
        case finished = "Finished"

        var id: String { rawValue }
    }

    /// The one explicit load state of the list area.
    enum LoadPhase: Equatable {
        case loading
        case loaded
        case empty
        /// The provider plan cannot answer this date (outside its rolling
        /// fixture window). Deterministic — not a network error.
        case dateUnavailable(message: String)
        /// The proxy's upstream daily data quota is spent and no cached
        /// answer exists for this day. Transient — resolves when the quota
        /// resets (00:00 UTC), so the UI invites a retry later, not a
        /// different date.
        case dailyLimit
        /// Transient failure: connectivity, quota, provider outage, …
        case failed(message: String)
    }

    static let selectedDayDefaultsKey = "Matches.selectedDayStart"

    /// Journal dictionary key: fixture ids only identify a match within one
    /// provider's id space, so HL-sourced fixtures must not collide with
    /// API-Football ones.
    struct JournalKey: Hashable {
        let provider: MatchDataProviderID
        let fixtureId: Int
    }

    private(set) var matches: [FootballMatch] = []
    private(set) var journalsByFixture: [JournalKey: MatchJournal] = [:]
    /// Journal rows with their stored snapshots, kept for identity-based
    /// badge lookup when a fixture arrives under the other provider's id.
    private(set) var journalEntries: [JournalEntry] = []
    private(set) var phase: LoadPhase = .loading
    /// The last successful load could not refresh every competition (the
    /// proxy served part of the day from a stale copy) — the list shows a
    /// small notice instead of implying full coverage.
    private(set) var isPartialDay = false

    /// Client-side filters: they reshape `visibleMatches` without ever
    /// re-querying the provider, so filter taps cannot fan out requests.
    /// Any explicit selection — tap or code — opts out of the adaptive
    /// default forever after (the default itself only ever applies once).
    var statusFilter: StatusFilter = .live {
        didSet {
            if !applyingAdaptiveFilter { filterChosenByUser = true }
        }
    }
    var competitionFilter: Int?
    var searchText = ""

    /// Set by the UI when the user taps a status segment; until a selection
    /// happens the filter follows the day's content (see
    /// `applyAdaptiveStatusFilter`).
    func setUserStatusFilter(_ filter: StatusFilter) {
        statusFilter = filter
    }

    /// True when competition/search filters actively hide loaded fixtures —
    /// what separates a genuinely empty day from a filtered-empty one.
    var isFilteringActive: Bool {
        competitionFilter != nil || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Resets the filters that can empty a loaded day (keeps the status
    /// segment; it always shows something).
    func clearFilters() {
        competitionFilter = nil
        searchText = ""
    }

    /// The day the navigator points at. Defaults to the persisted day the
    /// user last navigated to, or today when nothing was saved; a persisted
    /// day is clamped back onto its own calendar day so restoring stays
    /// consistent across timezone/DST shifts.
    var selectedDate: Date {
        didSet {
            let calendar = Calendar.current
            if !calendar.isDate(selectedDate, inSameDayAs: oldValue) {
                defaults.set(
                    calendar.startOfDay(for: selectedDate).timeIntervalSinceReferenceDate,
                    forKey: Self.selectedDayDefaultsKey
                )
                // A segment tap is a decision about THIS day's list, not a
                // permanent mode: moving to another day re-enables the smart
                // default so the new day opens on whatever it actually has.
                filterChosenByUser = false
            }
        }
    }

    private let provider: any MatchProviding
    private let journalRepository: any JournalRepository
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    @ObservationIgnored private var inFlightQuery: QueryIdentity?
    @ObservationIgnored private var inFlightTask: Task<Void, Never>?
    @ObservationIgnored private var generation: Int = 0
    @ObservationIgnored private var capabilities: ProviderCapabilities?
    @ObservationIgnored private var filterChosenByUser = false
    @ObservationIgnored private var applyingAdaptiveFilter = false

    /// What one provider request answers: the selected local calendar day.
    struct QueryIdentity: Hashable {
        let dayStart: Date
    }

    var queryIdentity: QueryIdentity {
        QueryIdentity(dayStart: Calendar.current.startOfDay(for: selectedDate))
    }

    init(
        provider: any MatchProviding,
        journalRepository: any JournalRepository,
        defaults: UserDefaults = .standard,
        now: (@Sendable () -> Date)? = nil
    ) {
        self.provider = provider
        self.journalRepository = journalRepository
        self.defaults = defaults
        self.now = now ?? { Date() }
        if defaults.object(forKey: Self.selectedDayDefaultsKey) != nil,
           defaults.double(forKey: Self.selectedDayDefaultsKey) > 0 {
            let saved = Date(timeIntervalSinceReferenceDate: defaults.double(forKey: Self.selectedDayDefaultsKey))
            self.selectedDate = Calendar.current.startOfDay(for: saved)
        } else {
            self.selectedDate = Calendar.current.startOfDay(for: self.now())
        }
    }

    /// Back-compat accessor: the list's error message when the phase failed.
    var errorMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    var isLoading: Bool { phase == .loading }

    var isViewingToday: Bool {
        Calendar.current.isDate(selectedDate, inSameDayAs: now())
    }

    func goToToday() { selectedDate = Calendar.current.startOfDay(for: now()) }

    var visibleMatches: [FootballMatch] {
        matches.filter { match in
            guard matchesStatusFilter(match) else { return false }
            if let competitionFilter, match.competition.id != competitionFilter { return false }
            if !searchText.isEmpty {
                let needle = searchText.lowercased()
                let haystack = "\(match.homeTeam.name) \(match.awayTeam.name) \(match.competition.name)"
                    .lowercased()
                guard haystack.contains(needle) else { return false }
            }
            // A fixture is only ever listed under its own local calendar day,
            // never under whatever `selectedDate` happens to be.
            return Calendar.current.isDate(match.kickoffDate, inSameDayAs: selectedDate)
        }
    }

    var liveCount: Int {
        matches.filter { $0.status.isLive }.count
    }

    func journal(for match: FootballMatch) -> MatchJournal? {
        if let exact = journalsByFixture[
            JournalKey(provider: match.provider, fixtureId: match.providerFixtureId)] {
            return exact
        }
        // The journal may exist under the other provider's id: same link
        // rule as the repository (competition + kickoff + normalized names),
        // so the badge survives the provider switch even before the match
        // is ever opened and linked.
        return journalEntries
            .first { MatchIdentity.isSameMatch($0.matchInfo, match) }?
            .journal
    }

    func analysisState(for match: FootballMatch) -> TLAnalysisBadge.State {
        guard let journal = journal(for: match) else { return .none }
        return journal.analysisStatus == .completed ? .completed : .inProgress
    }

    /// Load the currently selected day. Safe to call from every lifecycle
    /// trigger (`.task(id:)`, pull-to-refresh, Retry): a request already in
    /// flight for the same identity is awaited, not duplicated; a load whose
    /// identity has been superseded is cancelled and its outcome (success,
    /// failure or cancellation) can never touch the state.
    func load() async {
        while !Task.isCancelled {
            let identity = queryIdentity

            if let task = inFlightTask, inFlightQuery == identity {
                // Joiner (e.g. pull-to-refresh while `.task(id:)` already
                // loads this day): wait for the shared request instead of
                // firing a second one.
                await task.value
                switch phase {
                case .loading where queryIdentity == identity:
                    // The leader died unsettled (cancelled): take over the
                    // load instead of leaving a permanent spinner.
                    continue
                default:
                    return
                }
            }

            // Become the leader for `identity`, superseding — and cancelling
            // — any older day's request.
            inFlightTask?.cancel()
            generation += 1
            let myGeneration = generation
            inFlightQuery = identity
            let query = Task { await self.performLoad(identity, generation: myGeneration) }
            inFlightTask = query
            await withTaskCancellationHandler {
                await query.value
            } onCancel: {
                query.cancel()
            }
            // Ownership was already released inside `performLoad` when this
            // load is still the current one; if a newer leader superseded it,
            // that leader owns the state and must not be cleared here.
            return
        }
    }

    private func performLoad(_ identity: QueryIdentity, generation myGeneration: Int) async {
        defer {
            // Release ownership as part of finishing, so joiners waking on
            // this task's completion see a consistent state.
            if myGeneration == generation {
                inFlightQuery = nil
                inFlightTask = nil
            }
        }
        phase = .loading
        // Never show the previous date's cards while (or after) a new date
        // loads — a failed request must leave an unrelated day's fixtures
        // off screen.
        matches = []
        journalsByFixture = [:]
        journalEntries = []
        isPartialDay = false

        // Deterministic plan limitation: answer it locally, without burning
        // a request the provider is known to reject. The proxy's live
        // capability report wins when present: with the Highlightly
        // fallback configured it answers a far wider window than the bare
        // AF free plan.
        if let range = await effectiveDateRange(), !range.contains(identity.dayStart) {
            phase = .dateUnavailable(message: Self.dateUnavailableMessage(range: range))
            return
        }

        // Single-day fetch: the provider is asked for exactly this day.
        do {
            async let fetchedMatches = provider.matchesResult(
                competitionID: nil, on: identity.dayStart)
            async let entries = journalRepository.allEntries()
            let result = try await fetchedMatches
            let journalEntries = try await entries
            try Task.checkCancellation()
            guard myGeneration == generation, queryIdentity == identity else { return }
            matches = result.matches
            isPartialDay = result.partial
            rebuildJournalIndex(from: journalEntries)
            applyAdaptiveStatusFilter()
            phase = result.matches.isEmpty ? .empty : .loaded
        } catch is CancellationError {
            // Superseded by a newer selection or the view disappeared: the
            // load owning `generation` paints the state, not this one.
        } catch {
            guard myGeneration == generation, queryIdentity == identity else { return }
            isPartialDay = false
            if case .dateOutsideProviderWindow = error as? MatchProviderError {
                // The plan refused this date between the window check and the
                // call (the clock rolled past the window edge) — same explicit
                // state, computed from the provider's current window.
                phase = .dateUnavailable(
                    message: Self.dateUnavailableMessage(range: await effectiveDateRange()))
            } else if case .quotaExhausted = error as? MatchProviderError {
                // Upstream daily quota spent with nothing cached: its own
                // state so the screen says "daily data limit", never "the
                // plan does not supply this date".
                phase = .dailyLimit
            } else {
                phase = .failed(message: "Could not load matches. Please try again.")
            }
        }
    }

    /// The date interval the screen may actually load: the proxy's live
    /// capability report (cached for the view model's lifetime; the Edge
    /// Function answers `status` from configuration, cached server-side)
    /// when available, otherwise the provider's static window.
    private func effectiveDateRange() async -> DateInterval? {
        if capabilities == nil {
            capabilities = await provider.capabilities()
        }
        return capabilities?.supportedDateRange ?? provider.supportedDateRange
    }

    private static func dateUnavailableMessage(range: DateInterval?) -> String {
        guard let range else {
            return "The data plan behind the live provider does not supply fixtures for this date."
        }
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("EEEdMMM")
        let first = formatter.string(from: range.start)
        let last = formatter.string(from: range.end.addingTimeInterval(-1))
        return "The current data plan only provides fixtures for a rolling window of dates (\(first) – \(last)). Pick a date inside it, or jump back to today."
    }

    private func matchesStatusFilter(_ match: FootballMatch) -> Bool {
        matchesStatusFilter(match, as: statusFilter)
    }

    /// Opening on the Live segment during a quiet afternoon shows an empty
    /// list, which reads like a bug. Until the user taps a segment, the
    /// selection follows the loaded day: Live when anything is in play,
    /// otherwise Upcoming, falling back to Finished on a fully played day.
    private func applyAdaptiveStatusFilter() {
        guard !filterChosenByUser, !matches.isEmpty else { return }
        let pick: StatusFilter
        if matches.contains(where: { $0.status.isLive }) {
            pick = .live
        } else if matches.contains(where: { matchesStatusFilter($0, as: .upcoming) }) {
            pick = .upcoming
        } else {
            pick = .finished
        }
        applyingAdaptiveFilter = true
        statusFilter = pick
        applyingAdaptiveFilter = false
    }

    private func matchesStatusFilter(_ match: FootballMatch, as filter: StatusFilter) -> Bool {
        switch filter {
        case .upcoming:
            if case .scheduled = match.status { return true }
            if case .postponed = match.status { return true }
            return false
        case .live:
            return match.status.isLive
        case .finished:
            // Abandoned and cancelled fixtures are final states with results
            // that stand — they belong under Finished, never vanished or
            // filed as upcoming. The card badges them distinctly.
            switch match.status {
            case .finished, .abandoned, .cancelled: return true
            default: return false
            }
        }
    }

    /// The segment the filtered-empty state should point at: the first one
    /// (Live, then Upcoming, then Finished) that actually holds fixtures of
    /// the loaded day. nil when every segment is empty too, so the UI never
    /// offers a jump into another void.
    var segmentWithFixtures: StatusFilter? {
        guard !matches.isEmpty else { return nil }
        for candidate in [StatusFilter.live, .upcoming, .finished]
        where matches.contains(where: { matchesStatusFilter($0, as: candidate) }) {
            return candidate
        }
        return nil
    }

    /// The "Show matches" action of the filtered-empty state.
    func showAvailableMatches() {
        if let segment = segmentWithFixtures {
            setUserStatusFilter(segment)
        }
    }

    private func rebuildJournalIndex(from entries: [JournalEntry]) {
        journalEntries = entries
        var index: [JournalKey: MatchJournal] = [:]
        for entry in entries {
            index[JournalKey(
                provider: entry.matchInfo.provider ?? .apiFootball,
                fixtureId: entry.matchInfo.fixtureId)] = entry.journal
            // Linked references are exact hits too (rule: linking stores
            // the newly seen address for the next open).
            for ref in entry.journal.linkedRefs {
                index[JournalKey(provider: ref.provider, fixtureId: ref.fixtureId)] = entry.journal
            }
        }
        journalsByFixture = index
    }

    /// Re-reads the local journal store after returning from a match screen
    /// (an analysis may have started or completed there) without touching
    /// the provider.
    func refreshJournals() async {
        guard let entries = try? await journalRepository.allEntries() else { return }
        rebuildJournalIndex(from: entries)
    }

    /// The date range the date picker may offer: the proxy's live capability
    /// report when known, else the provider's static window.
    func supportedDateRange() async -> DateInterval? {
        await effectiveDateRange()
    }
}
