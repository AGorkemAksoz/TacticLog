import SwiftUI

/// Match Preview / Details screen (designs 02, 02a, 02b, 02c).
/// Shell quality for Milestone 1: header, lineups, tactical notes, CTA.
struct MatchPreviewView: View {
    let match: FootballMatch

    @Environment(AppEnvironment.self) private var environment
    @State private var viewModel: MatchPreviewViewModel?
    @State private var showMatchRoom = false
    /// Finished matches open with lineups folded away (design 11.22.19);
    /// live matches open expanded (11.22.15). A user tap takes over after that.
    @State private var lineupsExpanded: Bool?
    @State private var lineupTeam: LineupTeam = .home

    enum LineupTeam: String, CaseIterable, Identifiable {
        case home, away
        var id: Self { self }
    }

    var body: some View {
        Group {
            if let viewModel {
                content(viewModel)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TLColor.background)
        .navigationTitle("Match Preview")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await viewModel?.load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(TLColor.textSecondary)
                }
                .accessibilityLabel("Refresh match data")
            }
        }
        .task {
            if viewModel == nil {
                viewModel = MatchPreviewViewModel(
                    match: match,
                    provider: environment.matchProvider,
                    journalRepository: environment.journalRepository
                )
            }
            await viewModel?.load()
            if lineupsExpanded == nil, let viewModel {
                lineupsExpanded = viewModel.match.status.isLive
            }
            #if DEBUG
            // Screenshot/QA seam: TL_TEST_START_TIMES=<n> runs the CTA's
            // start path n times without a tap; the log line proves the
            // idempotence (n=2 must still leave exactly one journal).
            if let viewModel,
               let times = ProcessInfo.processInfo.environment["TL_TEST_START_TIMES"],
               let count = Int(times), count > 0 {
                for _ in 0..<count { await viewModel.startAnalysis() }
                let total = (try? await environment.journalRepository.allEntries().count) ?? -1
                let mine = (try? await environment.journalRepository.journal(
                    forFixtureId: viewModel.match.providerFixtureId,
                    provider: viewModel.match.provider)) != nil ? 1 : 0
                NSLog("TLQA start-times journalsTotal=%d journalForThisFixture=%d state=%@",
                      total, mine, String(describing: viewModel.actionState))
            }
            #endif
        }
        // Live cadence: the proxy caches live answers for five minutes per
        // user, so refreshing any faster would only re-read the same data.
        .task(id: viewModel?.shouldPollForUpdates) {
            guard viewModel?.shouldPollForUpdates == true else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(MatchPreviewViewModel.livePollInterval))
                guard !Task.isCancelled else { return }
                await viewModel?.load()
            }
        }
        .navigationDestination(isPresented: $showMatchRoom) {
            if let journal = viewModel?.journal {
                MatchRoomView(match: match, journalID: journal.id)
            }
        }
    }

    @MainActor
    private func content(_ viewModel: MatchPreviewViewModel) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: TLSpacing.md) {
                    headerCard(viewModel)
                    lineupsSection(viewModel)
                    tacticalNotesSection(viewModel)
                }
                .padding(.horizontal, TLSpacing.md)
                .padding(.bottom, TLSpacing.md)
            }
            footer(viewModel)
        }
    }

    // MARK: Header

    @MainActor
    @ViewBuilder
    private func headerCard(_ viewModel: MatchPreviewViewModel) -> some View {
        // Shadow the screen's input match: after a refresh the view model
        // holds the newest status/score, and the scoreboard must show it.
        let match = viewModel.match
        TLCard {
            VStack(spacing: TLSpacing.sm) {
                HStack {
                    TLCompetitionPill(name: match.competition.name)
                    Spacer()
                    statusChip(for: match)
                }
                HStack(spacing: TLSpacing.sm) {
                    VStack(spacing: TLSpacing.xs) {
                        TLTeamBadge(code: match.homeTeam.code, logoURL: match.homeTeam.logoURL, size: 46)
                        Text(match.homeTeam.name)
                            .font(TLFont.bodyMedium)
                            .foregroundStyle(TLColor.textPrimary)
                            .lineLimit(1)
                        Text("Home")
                            .font(TLFont.label)
                            .foregroundStyle(TLColor.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: TLSpacing.xxs) {
                        Text(match.score?.display ?? kickoffTime(match))
                            .font(match.score != nil ? TLFont.display : TLFont.display)
                            .foregroundStyle(TLColor.textPrimary)
                        if match.score != nil, let venue = match.venue {
                            Text(venue)
                                .font(TLFont.label)
                                .foregroundStyle(TLColor.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    VStack(spacing: TLSpacing.xs) {
                        TLTeamBadge(code: match.awayTeam.code, logoURL: match.awayTeam.logoURL, size: 46)
                        Text(match.awayTeam.name)
                            .font(TLFont.bodyMedium)
                            .foregroundStyle(TLColor.textPrimary)
                            .lineLimit(1)
                        Text("Away")
                            .font(TLFont.label)
                            .foregroundStyle(TLColor.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(.vertical, TLSpacing.xs)
            }
        }
    }

    @ViewBuilder
    private func statusChip(for match: FootballMatch) -> some View {
        switch MatchPreviewChip.of(match) {
        case .live(let minuteText):
            TLLiveBadge(minuteText: minuteText)
        case .pill(let kind):
            TLStatusPill(kind: kind)
        }
    }

    private func kickoffTime(_ match: FootballMatch) -> String {
        return MatchPreviewChip.kickoffText(for: match)
    }

    // MARK: Lineups

    @MainActor
    @ViewBuilder
    private func lineupsSection(_ viewModel: MatchPreviewViewModel) -> some View {
        let available = viewModel.lineups?.isAvailable == true
        VStack(alignment: .leading, spacing: TLSpacing.sm) {
            TLSectionHeader(title: "Starting Lineups", systemImage: "list.number") {
                if available {
                    TLTagChip(
                        title: viewModel.match.status.isLive ? "Confirmed XI" : "Confirmed lineups",
                        systemImage: "checkmark"
                    )
                }
            }
            if available {
                lineupCard(viewModel)
            } else if viewModel.lineupsLoadFailed {
                lineupFailureCard(viewModel)
            } else {
                TLCard {
                    TLEmptyState(
                        systemImage: "person.3.dash",
                        title: "Lineups not announced",
                        message: viewModel.match.status.isLive || viewModel.match.status.isFinished
                            ? "The squads for this match were never confirmed."
                            : "Confirmed starting XI will be available closer to kickoff."
                    )
                }
            }
        }
    }

    /// Announced lineups: a collapsible card (finished matches open folded,
    /// live matches open expanded) with a Home/Away switch inside.
    @MainActor
    @ViewBuilder
    private func lineupCard(_ viewModel: MatchPreviewViewModel) -> some View {
        let lineups = viewModel.lineups!
        TLCard {
            Button {
                withAnimation(.snappy) { lineupsExpanded = !(lineupsExpanded ?? false) }
            } label: {
                HStack(spacing: TLSpacing.xs) {
                    Text("Lineup & Formation")
                        .font(TLFont.captionMedium)
                        .foregroundStyle(TLColor.textPrimary)
                    Spacer()
                    Image(systemName: (lineupsExpanded ?? false) ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TLColor.textSecondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Toggle lineup section")

            if lineupsExpanded ?? false {
                VStack(alignment: .leading, spacing: TLSpacing.sm) {
                    TLSegmentedPicker(
                        options: LineupTeam.allCases,
                        title: { team in
                            team == .home ? viewModel.match.homeTeam.name : viewModel.match.awayTeam.name
                        },
                        selection: $lineupTeam
                    )
                    lineupColumn(lineupTeam == .home ? lineups.home : lineups.away)
                }
                .padding(.top, TLSpacing.xs)
            }
        }
    }

    /// A failed lineups fetch is NOT "not announced": say it failed and let
    /// the user retry, never claim the source has nothing.
    @MainActor
    private func lineupFailureCard(_ viewModel: MatchPreviewViewModel) -> some View {
        TLCard {
            HStack(spacing: TLSpacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lineups could not be loaded.")
                        .font(TLFont.captionMedium)
                        .foregroundStyle(TLColor.textPrimary)
                    Text("This is a connection problem, not a missing lineup.")
                        .font(TLFont.caption)
                        .foregroundStyle(TLColor.textSecondary)
                }
                Spacer(minLength: TLSpacing.sm)
                Button("Retry") {
                    Task { await viewModel.load() }
                }
                .font(TLFont.captionMedium)
                .foregroundStyle(TLColor.primary)
            }
        }
    }

    @MainActor
    private func lineupColumn(_ lineup: TeamLineup) -> some View {
        TLInnerCard {
            VStack(alignment: .leading, spacing: TLSpacing.xs) {
                HStack {
                    Text(lineup.team.name)
                        .font(TLFont.captionMedium)
                        .foregroundStyle(TLColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: TLSpacing.xxs)
                    if let formation = lineup.formation {
                        Text(formation.rawLabel)
                            .font(TLFont.label)
                            .foregroundStyle(TLColor.tertiary)
                            .padding(.horizontal, TLSpacing.xs)
                            .frame(height: 18)
                            .background(TLColor.tertiarySubtle)
                            .clipShape(Capsule())
                    }
                }
                Divider().overlay(TLColor.divider)
                ForEach(lineup.players) { player in
                    HStack(spacing: TLSpacing.xs) {
                        Text(player.shirtNumber.map(String.init) ?? "–")
                            .font(TLFont.label)
                            .foregroundStyle(TLColor.textSecondary)
                            .frame(width: 18, alignment: .trailing)
                        Text(player.name)
                            .font(TLFont.caption)
                            .foregroundStyle(TLColor.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Spacer(minLength: TLSpacing.xxs)
                        Text(player.position.rawValue)
                            .font(TLFont.label)
                            .foregroundStyle(TLColor.textSecondary)
                    }
                }
                if !lineup.substitutes.isEmpty {
                    Text("Substitutes")
                        .font(TLFont.label)
                        .foregroundStyle(TLColor.textSecondary)
                        .padding(.top, TLSpacing.xxs)
                    ForEach(lineup.substitutes) { player in
                        HStack(spacing: TLSpacing.xs) {
                            Text(player.shirtNumber.map(String.init) ?? "–")
                                .font(TLFont.label)
                                .foregroundStyle(TLColor.textSecondary)
                                .frame(width: 18, alignment: .trailing)
                            Text(player.name)
                                .font(TLFont.caption)
                                .foregroundStyle(TLColor.textSecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                }
            }
        }
    }

    // MARK: Tactical notes

    @MainActor
    private func tacticalNotesSection(_ viewModel: MatchPreviewViewModel) -> some View {
        VStack(alignment: .leading, spacing: TLSpacing.sm) {
            TLSectionHeader(title: "Tactical Notes", systemImage: "scope")
            if viewModel.notes.isEmpty {
                TLCard {
                    VStack(spacing: TLSpacing.sm) {
                        Text("Your tactical journal starts here.")
                            .font(TLFont.bodyMedium)
                            .foregroundStyle(TLColor.textPrimary)
                            .frame(maxWidth: .infinity)
                        Text("Record your first observation about this match.")
                            .font(TLFont.caption)
                            .foregroundStyle(TLColor.textSecondary)
                            .frame(maxWidth: .infinity)
                        TLSecondaryButton(title: "Add First Observation") {
                            // Full Quick Observation flow arrives in Milestone 6.
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.vertical, TLSpacing.xs)
                }
            } else {
                TLCard {
                    VStack(alignment: .leading, spacing: TLSpacing.sm) {
                        ForEach(viewModel.notes) { note in
                            noteRow(note, viewModel: viewModel)
                            if note.id != viewModel.notes.last?.id {
                                Divider().overlay(TLColor.divider)
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func noteRow(_ note: MatchNote, viewModel: MatchPreviewViewModel) -> some View {
        VStack(alignment: .leading, spacing: TLSpacing.xs) {
            HStack(spacing: TLSpacing.xs) {
                Text(Self.noteLeadText(note, in: viewModel.match))
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.primary)
                    .lineLimit(1)
                Spacer(minLength: TLSpacing.xs)
                Text("User Observation")
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.textSecondary)
            }
            Text(note.content)
                .font(TLFont.caption)
                .foregroundStyle(TLColor.textPrimary)
        }
    }

    /// "Arsenal • 58' • Pressing" — the design's note attribution: the team
    /// the note is about (never silently the home side), the minute with
    /// stoppage rendered 90+3, and the category.
    static func noteLeadText(_ note: MatchNote, in match: FootballMatch) -> String {
        let team: String
        switch note.teamRef {
        case .home: team = match.homeTeam.name
        case .away: team = match.awayTeam.name
        case .both: team = "Both teams"
        }
        var parts = [team]
        if let minute = note.minute {
            let label = (note.addedTime ?? 0) > 0 ? "\(minute)+\(note.addedTime!)" : "\(minute)"
            parts.append("\(label)'")
        }
        parts.append(note.category.title)
        return parts.joined(separator: " • ")
    }

    // MARK: Footer CTA

    @MainActor
    private func footer(_ viewModel: MatchPreviewViewModel) -> some View {
        VStack(spacing: TLSpacing.xs) {
            TLPrimaryButton(
                title: viewModel.actionState.buttonTitle,
                systemImage: "square.and.pencil",
                isEnabled: !viewModel.isStartingAnalysis
            ) {
                Task {
                    if viewModel.journal == nil {
                        // Only open the room once a journal provably exists;
                        // a failed start must not navigate into a void.
                        guard await viewModel.startAnalysis() != nil else { return }
                    }
                    showMatchRoom = true
                }
            }
            if let error = viewModel.startAnalysisError {
                Text(error)
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.danger)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: TLSpacing.xs) {
                Circle()
                    .fill(TLColor.primary)
                    .frame(width: 5, height: 5)
                Text(viewModel.actionState.footerHint)
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.textSecondary)
            }
            // Honest freshness marker: when the scoreboard data was last
            // known-good, without competing with the CTA for attention.
            if viewModel.matchLoadFailed {
                // The fixture fetch failed: the state above is stale, so
                // say so instead of letting silence imply freshness.
                Text("Couldn’t refresh — showing the last known state.")
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.danger)
            }
            if let lastUpdated = viewModel.lastUpdated {
                Text("Updated \(lastUpdated, format: .dateTime.hour().minute())")
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.textSecondary)
            }
        }
        .padding(.horizontal, TLSpacing.md)
        .padding(.top, TLSpacing.xs)
        .padding(.bottom, TLSpacing.sm)
        .background(TLColor.background)
    }
}

/// Which chip the preview scoreboard shows for a fixture. The mapping is
/// kept pure (and tested) because the header had its own copy that fell
/// through to "Upcoming" for abandoned and cancelled matches — the same
/// states MatchCardView badges explicitly.
enum MatchPreviewChip: Equatable {
    case live(minuteText: String)
    case pill(TLStatusPill.Kind)

    static func of(_ match: FootballMatch) -> MatchPreviewChip {
        if match.status.isLive, let minute = match.status.displayMinute {
            return .live(minuteText: minute)
        }
        if match.status.isFinished { return .pill(.finished) }
        switch match.status {
        case .halftime: return .pill(.halftime)
        case .postponed: return .pill(.postponed)
        case .abandoned: return .pill(.abandoned)
        case .cancelled: return .pill(.cancelled)
        default: return .pill(.upcoming(kickoffText(for: match)))
        }
    }

    static func kickoffText(for match: FootballMatch) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: match.kickoffDate)
    }
}
