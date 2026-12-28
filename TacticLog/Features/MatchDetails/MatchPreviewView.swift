import SwiftUI

/// Match Preview / Details screen (designs 02, 02a, 02b, 02c).
/// Shell quality for Milestone 1: header, lineups, tactical notes, CTA.
struct MatchPreviewView: View {
    let match: FootballMatch

    @Environment(AppEnvironment.self) private var environment
    @State private var viewModel: MatchPreviewViewModel?
    @State private var showMatchRoom = false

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
                Image(systemName: "bookmark")
                    .foregroundStyle(TLColor.textSecondary)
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
    private func headerCard(_ viewModel: MatchPreviewViewModel) -> some View {
        TLCard {
            VStack(spacing: TLSpacing.sm) {
                HStack {
                    TLCompetitionPill(name: match.competition.name)
                    Spacer()
                    statusChip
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
                        Text(match.score?.display ?? kickoffTime)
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
    private var statusChip: some View {
        if match.status.isLive, let minute = match.status.displayMinute {
            TLLiveBadge(minuteText: minute)
        } else if match.status.isFinished {
            TLStatusPill(kind: .finished)
        } else if case .halftime = match.status {
            TLStatusPill(kind: .halftime)
        } else if case .postponed = match.status {
            TLStatusPill(kind: .postponed)
        } else {
            TLStatusPill(kind: .upcoming(kickoffTime))
        }
    }

    private var kickoffTime: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: match.kickoffDate)
    }

    // MARK: Lineups

    @MainActor
    private func lineupsSection(_ viewModel: MatchPreviewViewModel) -> some View {
        VStack(alignment: .leading, spacing: TLSpacing.sm) {
            TLSectionHeader(title: "Starting Lineups", systemImage: "list.number") {
                if let lineups = viewModel.lineups, lineups.isAvailable {
                    TLTagChip(title: lineups.home.isConfirmed ? "Confirmed XI" : "Announced", systemImage: "checkmark")
                } else {
                    TLTagChip(
                        title: "Lineup Not Available",
                        systemImage: "questionmark",
                        color: TLColor.textSecondary,
                        background: TLColor.secondarySurface
                    )
                }
            }
            if let lineups = viewModel.lineups, lineups.isAvailable {
                HStack(alignment: .top, spacing: TLSpacing.sm) {
                    lineupColumn(lineups.home)
                    lineupColumn(lineups.away)
                }
            } else {
                TLCard {
                    TLEmptyState(
                        systemImage: "person.3.dash",
                        title: "Lineups not announced",
                        message: "Confirmed starting XI will be available closer to kickoff."
                    )
                }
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
                Text("\(viewModel.match.homeTeam.code) • \(note.category.title)")
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.primary)
                Spacer()
                Text("User Observation")
                    .font(TLFont.label)
                    .foregroundStyle(TLColor.textSecondary)
            }
            Text(note.content)
                .font(TLFont.caption)
                .foregroundStyle(TLColor.textPrimary)
        }
    }

    // MARK: Footer CTA

    @MainActor
    private func footer(_ viewModel: MatchPreviewViewModel) -> some View {
        VStack(spacing: TLSpacing.xs) {
            TLPrimaryButton(title: viewModel.actionState.buttonTitle, systemImage: "square.and.pencil") {
                Task {
                    if viewModel.journal == nil {
                        await viewModel.startAnalysis()
                    }
                    showMatchRoom = true
                }
            }
            HStack(spacing: TLSpacing.xs) {
                Circle()
                    .fill(TLColor.primary)
                    .frame(width: 5, height: 5)
                Text(viewModel.actionState.footerHint)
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
