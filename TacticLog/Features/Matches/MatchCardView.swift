import SwiftUI

/// Match card from the Matches tab design (01): competition + status on top,
/// teams and score in the middle, personal analysis state and a CTA below.
struct MatchCardView: View {
    let match: FootballMatch
    let analysisState: TLAnalysisBadge.State
    var actionTitle: String = "Open Match Room"
    var action: () -> Void

    @Environment(AppEnvironment.self) private var environment
    @State private var lineups: MatchLineups?

    var body: some View {
        TLCard {
            VStack(alignment: .leading, spacing: TLSpacing.sm) {
                header
                scoreRow
                Divider().overlay(TLColor.divider)
                footer
            }
        }
        .task(id: match.providerFixtureId) {
            lineups = try? await environment.matchProvider.lineups(
                fixtureID: match.providerFixtureId, provider: match.provider
            )
        }
    }

    private var header: some View {
        HStack {
            Text(match.competition.name)
                .font(TLFont.caption)
                .foregroundStyle(TLColor.textSecondary)
            Spacer()
            statusBadge
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if let minute = match.status.displayMinute {
            if match.status.isLive {
                TLLiveBadge(minuteText: minute)
            } else {
                TLStatusPill(kind: match.status.isFinished ? .finished : .halftime)
            }
        } else if case .postponed = match.status {
            TLStatusPill(kind: .postponed)
        } else if case .abandoned = match.status {
            TLStatusPill(kind: .abandoned)
        } else if case .cancelled = match.status {
            TLStatusPill(kind: .cancelled)
        } else {
            TLStatusPill(kind: .upcoming(kickoffText))
        }
    }

    private var scoreRow: some View {
        HStack(spacing: TLSpacing.sm) {
            teamColumn(match.homeTeam, formationSide: .home, alignment: .trailing)
            Spacer(minLength: TLSpacing.xs)
            scoreBox
            Spacer(minLength: TLSpacing.xs)
            teamColumn(match.awayTeam, formationSide: .away, alignment: .leading)
        }
    }

    private func teamColumn(
        _ team: Team,
        formationSide: TeamSide,
        alignment: HorizontalAlignment
    ) -> some View {
        HStack(alignment: .center, spacing: TLSpacing.xs) {
            if alignment == .leading {
                TLTeamBadge(code: team.code, logoURL: team.logoURL)
                VStack(alignment: .leading, spacing: TLSpacing.xxs) {
                    Text(team.name)
                        .font(TLFont.bodySemiBold)
                        .foregroundStyle(TLColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    formationText(formationSide)
                }
            } else {
                VStack(alignment: .trailing, spacing: TLSpacing.xxs) {
                    Text(team.name)
                        .font(TLFont.bodySemiBold)
                        .foregroundStyle(TLColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    formationText(formationSide)
                }
                TLTeamBadge(code: team.code, logoURL: team.logoURL)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)
    }

    /// Formation labels are provider data; hidden until lineup data exists
    /// for the fixture.
    @ViewBuilder
    private func formationText(_ side: TeamSide) -> some View {
        Text(formationLabel(for: side))
            .font(TLFont.label)
            .foregroundStyle(TLColor.textSecondary)
            .opacity(formationLabel(for: side).isEmpty ? 0 : 1)
    }

    private func formationLabel(for side: TeamSide) -> String {
        guard let lineups else { return "" }
        let lineup = side == .home ? lineups.home : lineups.away
        return lineup.formation?.rawLabel ?? ""
    }

    private var scoreBox: some View {
        Text(match.score?.display ?? "– –")
            .font(TLFont.score)
            .foregroundStyle(TLColor.textPrimary)
            .padding(.horizontal, TLSpacing.sm)
            .frame(height: 44)
            .background(TLColor.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous)
                    .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
            )
            .accessibilityLabel(match.score.map { "Score \($0.home) to \($0.away)" } ?? "No score yet")
    }

    private var footer: some View {
        HStack {
            TLAnalysisBadge(state: analysisState)
            Spacer()
            TLInlinePrimaryButton(title: actionTitle, action: action)
        }
    }

    private var kickoffText: String {
        Self.kickoffLabel(match.kickoffDate)
    }

    /// Kickoff wall-clock time in the device's local timezone, formatted
    /// from the absolute kickoff instant — never derived from the screen's
    /// selected day.
    static func kickoffLabel(_ kickoff: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: kickoff)
    }
}
