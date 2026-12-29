import SwiftUI

/// Match Room: the main workspace for a single match. Three internal
/// sections share the same match + analysis context. Full behavior lands
/// in Milestone 4 (Overview/Timeline) and Milestone 5 (Tactics); this
/// shell wires the navigation and preserves context across sections.
struct MatchRoomView: View {
    let match: FootballMatch
    let journalID: UUID

    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case tactics = "Tactics"
        case timeline = "Timeline"

        var id: String { rawValue }
    }

    @State private var section: Section = .overview

    var body: some View {
        VStack(spacing: TLSpacing.sm) {
            roomHeader
            TLTabSwitcher(options: Section.allCases, title: { $0.rawValue }, selection: $section)
                .padding(.horizontal, TLSpacing.md)
            Group {
                switch section {
                case .overview: MatchRoomOverviewView(match: match, journalID: journalID)
                case .tactics: MatchRoomPlaceholderView(
                    systemImage: "sportscourt",
                    title: "Tactical Board",
                    message: "The pitch workspace arrives with the Tactical Board milestone."
                )
                case .timeline: MatchRoomPlaceholderView(
                    systemImage: "timeline.selection",
                    title: "Timeline",
                    message: "Match events, observations and snapshots merge here."
                )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(TLColor.background)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var roomHeader: some View {
        HStack(spacing: TLSpacing.sm) {
            TLTeamBadge(code: match.homeTeam.code, logoURL: match.homeTeam.logoURL, size: 28)
            Text(match.homeTeam.name)
                .font(TLFont.captionMedium)
                .foregroundStyle(TLColor.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: TLSpacing.xs)
            Text(match.score?.display ?? kickoffTime)
                .font(TLFont.headline)
                .foregroundStyle(TLColor.textPrimary)
                .padding(.horizontal, TLSpacing.sm)
                .frame(height: 30)
                .background(TLColor.secondarySurface)
                .clipShape(RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous)
                        .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
                )
            Spacer(minLength: TLSpacing.xs)
            Text(match.awayTeam.name)
                .font(TLFont.captionMedium)
                .foregroundStyle(TLColor.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            TLTeamBadge(code: match.awayTeam.code, logoURL: match.awayTeam.logoURL, size: 28)
        }
        .padding(.horizontal, TLSpacing.md)
        .padding(.top, TLSpacing.xs)
    }

    private var kickoffTime: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: match.kickoffDate)
    }
}

/// Overview section shell (design 03): analysis progress, assessment card,
/// initial formations and latest content placeholders + Quick Observation.
struct MatchRoomOverviewView: View {
    let match: FootballMatch
    let journalID: UUID

    @Environment(AppEnvironment.self) private var environment
    @State private var journal: MatchJournal?
    @State private var notes: [MatchNote] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TLSpacing.md) {
                analysisProgress
                assessmentPlaceholder
                quickObservationButton
            }
            .padding(.horizontal, TLSpacing.md)
            .padding(.bottom, TLSpacing.lg)
        }
        .task {
            journal = try? await environment.journalRepository.journal(
                forFixtureId: match.providerFixtureId, provider: match.provider
            )
            notes = (try? await environment.journalRepository.notes(journalId: journalID)) ?? []
        }
    }

    private var analysisProgress: some View {
        TLCard {
            VStack(alignment: .leading, spacing: TLSpacing.sm) {
                HStack {
                    Text("ANALYSIS PROGRESS")
                        .font(TLFont.label)
                        .foregroundStyle(TLColor.textSecondary)
                    Spacer()
                    Text(journal?.currentPhase.title ?? AnalysisPhase.preMatch.title)
                        .font(TLFont.captionMedium)
                        .foregroundStyle(TLColor.primary)
                }
                HStack(spacing: TLSpacing.xxs) {
                    ForEach(AnalysisPhase.allCases) { phase in
                        VStack(alignment: .leading, spacing: TLSpacing.xxs) {
                            Capsule()
                                .fill(phaseFill(phase))
                                .frame(height: 4)
                            Text(phase.title)
                                .font(.inter(8, .medium))
                                .foregroundStyle(TLColor.textSecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    }
                }
            }
        }
    }

    private func phaseFill(_ phase: AnalysisPhase) -> Color {
        let current = journal?.currentPhase ?? .preMatch
        if phase.orderIndex < current.orderIndex { return TLColor.primary }
        if phase == current { return TLColor.tertiary }
        return TLColor.divider
    }

    private var assessmentPlaceholder: some View {
        TLHighlightCard {
            VStack(alignment: .leading, spacing: TLSpacing.sm) {
                HStack {
                    Image(systemName: "note.text")
                        .foregroundStyle(TLColor.primary)
                    Text("Your Match Assessment")
                        .font(TLFont.headline)
                        .foregroundStyle(TLColor.textPrimary)
                    Spacer()
                    TLTagChip(
                        title: match.score.map { "Data: \($0.display)" } ?? "Match Data",
                        color: TLColor.textSecondary,
                        background: TLColor.secondarySurface
                    )
                }
                Text(notes.isEmpty
                     ? "No observations yet. Use Quick Observation to record what you see."
                     : "Latest observation: \(notes.last?.content ?? "")")
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var quickObservationButton: some View {
        TLPrimaryButton(title: "Quick Observation", systemImage: "plus") {
            // Full Quick Observation sheet arrives in Milestone 6.
        }
    }
}

/// Shared placeholder for Match Room sections not implemented yet.
struct MatchRoomPlaceholderView: View {
    var systemImage: String
    var title: String
    var message: String

    var body: some View {
        VStack {
            Spacer()
            TLEmptyState(systemImage: systemImage, title: title, message: message)
            Spacer()
        }
        .padding(.horizontal, TLSpacing.md)
    }
}
