import SwiftUI

/// Green "• 64'" pill shown on live match cards and headers.
struct TLLiveBadge: View {
    var minuteText: String

    var body: some View {
        HStack(spacing: TLSpacing.xxs) {
            Circle()
                .fill(TLColor.primary)
                .frame(width: 6, height: 6)
            Text(minuteText)
                .font(TLFont.captionMedium)
        }
        .foregroundStyle(TLColor.primary)
        .padding(.horizontal, TLSpacing.sm)
        .frame(height: 24)
        .background(TLColor.liveBadgeBackground)
        .clipShape(Capsule())
        .accessibilityLabel("Live, \(minuteText)")
    }
}

/// Status pill used for upcoming / halftime / finished match states.
struct TLStatusPill: View {
    enum Kind: Equatable {
        case upcoming(String)
        case halftime
        case finished
        case postponed
        case abandoned
        case cancelled

        var text: String {
            switch self {
            case .upcoming(let kickoff): "Upcoming • \(kickoff) Kickoff"
            case .halftime: "HT"
            case .finished: "FT • Full Time"
            case .postponed: "Postponed"
            case .abandoned: "Abandoned"
            case .cancelled: "Cancelled"
            }
        }
    }

    var kind: Kind

    var body: some View {
        Text(kind.text)
            .font(TLFont.captionMedium)
            .foregroundStyle(TLColor.textSecondary)
            .padding(.horizontal, TLSpacing.sm)
            .frame(height: 24)
            .background(TLColor.secondarySurface)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth))
    }
}

/// Personal analysis state indicator used on match cards and journal rows.
/// Amber dot = in progress, green dot = completed, muted = no analysis.
struct TLAnalysisBadge: View {
    enum State {
        case none
        case inProgress
        case completed

        var text: String {
            switch self {
            case .none: "No Analysis"
            case .inProgress: "Analysis: In Progress"
            case .completed: "Analysis: Completed"
            }
        }

        var color: Color {
            switch self {
            case .none: TLColor.textSecondary
            case .inProgress: TLColor.tertiary
            case .completed: TLColor.primary
            }
        }
    }

    var state: State

    var body: some View {
        if state == .none {
            Text(state.text)
                .font(TLFont.captionMedium)
                .foregroundStyle(state.color)
        } else {
            HStack(spacing: TLSpacing.xxs) {
                Circle()
                    .fill(state.color)
                    .frame(width: 6, height: 6)
                Text(state.text)
                    .font(TLFont.captionMedium)
            }
            .foregroundStyle(state.color)
        }
    }
}

extension TLAnalysisBadge.State: Equatable {}

/// Small competition pill, e.g. "Premier League" with trophy icon.
struct TLCompetitionPill: View {
    var name: String

    var body: some View {
        HStack(spacing: TLSpacing.xxs) {
            Image(systemName: "trophy")
                .font(.system(size: 11, weight: .medium))
            Text(name)
                .font(TLFont.captionMedium)
        }
        .foregroundStyle(TLColor.textSecondary)
        .padding(.horizontal, TLSpacing.sm)
        .frame(height: 24)
        .background(TLColor.secondarySurface)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth))
    }
}
