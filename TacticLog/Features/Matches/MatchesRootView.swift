import SwiftUI

/// Matches tab (design 01): header, status segments, competition chips,
/// date navigation and the fixture list.
struct MatchesRootView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var viewModel: MatchesViewModel?

    var body: some View {
        NavigationStack {
            Group {
                if let viewModel {
                    MatchesContentView(viewModel: viewModel)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(TLColor.background)
                }
            }
            .navigationDestination(for: FootballMatch.self) { match in
                MatchPreviewView(match: match)
            }
        }
        .task {
            if viewModel == nil {
                let created = MatchesViewModel(
                    provider: environment.matchProvider,
                    journalRepository: environment.journalRepository
                )
                #if DEBUG
                // Screenshot/QA seam: launch with TL_TEST_DAY_OFFSET=<n> and
                // TL_TEST_FILTER=<upcoming|live|finished> to script the tab
                // in a simulator without a touch driver. Never set in
                // normal runs, so the shipped behaviour is untouched.
                if let offset = ProcessInfo.processInfo.environment["TL_TEST_DAY_OFFSET"],
                   let days = Int(offset),
                   let shifted = Calendar.current.date(byAdding: .day, value: days, to: .now) {
                    created.selectedDate = shifted
                }
                if let filter = ProcessInfo.processInfo.environment["TL_TEST_FILTER"],
                   let status = MatchesViewModel.StatusFilter(rawValue: filter.capitalized) {
                    created.statusFilter = status
                }
                #endif
                viewModel = created
                // The load itself runs exclusively through MatchesContentView's
                // `.task(id: queryIdentity)` — one lifecycle trigger, no
                // duplicate first requests.
            }
        }
    }
}

private struct MatchesContentView: View {
    @Bindable var viewModel: MatchesViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TLSpacing.md) {
                header
                TLSegmentedPicker(
                    options: MatchesViewModel.StatusFilter.allCases,
                    title: { $0.rawValue },
                    selection: $viewModel.statusFilter
                )
                competitionChips
                dateNavigator
                matchList
            }
            .padding(.horizontal, TLSpacing.md)
            .padding(.bottom, TLSpacing.lg)
        }
        .background(TLColor.background)
        .navigationTitle("Matches")
        .navigationBarTitleDisplayMode(.inline)
        // The single load trigger: SwiftUI cancels the in-flight request the
        // moment the identity (selected day) changes and starts the new one,
        // so rapid navigation cannot interleave stale responses.
        .task(id: viewModel.queryIdentity) {
            await viewModel.load()
        }
        .refreshable { await viewModel.load() }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("TacticLog")
                    .font(TLFont.title)
                    .foregroundStyle(TLColor.textPrimary)
                Text(Date.now, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.textSecondary)
            }
            Spacer()
            NavigationLink {
                JournalSearchPlaceholderView()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(TLColor.textSecondary)
                    .frame(width: 38, height: 38)
                    .background(TLColor.surface)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth))
            }
        }
        .padding(.top, TLSpacing.xs)
    }

    private var competitionChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: TLSpacing.xs) {
                TLFilterChip(
                    title: "All",
                    isSelected: viewModel.competitionFilter == nil
                ) {
                    viewModel.competitionFilter = nil
                }
                ForEach(MockFootballData.allCompetitions) { competition in
                    TLFilterChip(
                        title: competition.name,
                        isSelected: viewModel.competitionFilter == competition.id
                    ) {
                        viewModel.competitionFilter = competition.id
                    }
                }
            }
        }
    }

    private var dateNavigator: some View {
        HStack {
            Button {
                shiftDay(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .foregroundStyle(TLColor.textSecondary)
            }
            .accessibilityLabel("Previous day")
            Spacer()
            HStack(spacing: TLSpacing.xs) {
                Image(systemName: "calendar")
                    .font(.system(size: 13))
                    .foregroundStyle(TLColor.textSecondary)
                Text(viewModel.selectedDate, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                    .font(TLFont.captionMedium)
                    .foregroundStyle(TLColor.textPrimary)
                // The selected day is always explicit; today keeps its own
                // marker in the screen header. Once navigated away, a compact
                // action brings the user back in one tap.
                if !viewModel.isViewingToday {
                    Button("Today") {
                        viewModel.goToToday()
                    }
                    .font(TLFont.captionMedium)
                    .foregroundStyle(TLColor.primary)
                    .accessibilityLabel("Jump to today")
                }
            }
            Spacer()
            Button {
                shiftDay(1)
            } label: {
                Image(systemName: "chevron.right")
                    .foregroundStyle(TLColor.textSecondary)
            }
            .accessibilityLabel("Next day")
        }
        .padding(.vertical, TLSpacing.sm)
        .padding(.horizontal, TLSpacing.md)
        .background(TLColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: TLShape.button, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: TLShape.button, style: .continuous)
                .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
        )
    }

    @ViewBuilder
    private var matchList: some View {
        switch viewModel.phase {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, TLSpacing.xl)
        case .dateUnavailable(let message):
            TLEmptyState(
                systemImage: "calendar.badge.exclamationmark",
                title: "No data for this date",
                message: message,
                actionTitle: viewModel.isViewingToday ? nil : "Today"
            ) {
                viewModel.goToToday()
            }
        case .dailyLimit:
            TLEmptyState(
                systemImage: "hourglass",
                title: "Daily data limit reached",
                message: "The data source's daily request limit is used up and this day is not cached yet. Try again after the limit resets.",
                actionTitle: "Retry"
            ) {
                Task { await viewModel.load() }
            }
        case .failed(let message):
            TLEmptyState(
                systemImage: "wifi.exclamationmark",
                title: "Something went wrong",
                message: message,
                actionTitle: "Retry"
            ) {
                // Retries exactly the selected date (load() binds to the
                // current query identity).
                Task { await viewModel.load() }
            }
        case .empty:
            VStack(spacing: TLSpacing.sm) {
                if viewModel.isPartialDay {
                    partialNotice
                }
                TLEmptyState(
                    systemImage: "sportscourt",
                    title: "No matches",
                    message: "No fixtures match the current filters."
                )
            }
        case .loaded:
            if viewModel.visibleMatches.isEmpty {
                // Data exists for the day but the client-side filters hide it.
                TLEmptyState(
                    systemImage: "sportscourt",
                    title: "No matches",
                    message: "No fixtures match the current filters."
                )
            } else {
                LazyVStack(spacing: TLSpacing.sm) {
                if viewModel.isPartialDay {
                    partialNotice
                        .padding(.bottom, TLSpacing.xxs)
                }
                ForEach(viewModel.visibleMatches) { match in
                    NavigationLink(value: match) {
                        MatchCardView(
                            match: match,
                            analysisState: viewModel.analysisState(for: match)
                        ) {
                            // Card CTA and row tap lead to the same place.
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            }
        }
    }

    /// Season-cache degradation marker: the proxy could not refresh every
    /// competition for this day, so the list shows the newest known
    /// fixtures instead of claiming full coverage.
    private var partialNotice: some View {
        HStack(spacing: TLSpacing.xs) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.system(size: 12))
            Text("Some competitions could not be refreshed — showing the latest known fixtures.")
                .font(TLFont.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(TLColor.textSecondary)
        .padding(TLSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TLColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: TLShape.card, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func shiftDay(_ days: Int) {
        if let shifted = Calendar.current.date(byAdding: .day, value: days, to: viewModel.selectedDate) {
            viewModel.selectedDate = shifted
        }
    }
}

/// Placeholder until global search lands with the Journal milestone.
private struct JournalSearchPlaceholderView: View {
    var body: some View {
        TLEmptyState(
            systemImage: "magnifyingglass",
            title: "Search",
            message: "Search will cover matches and journal entries."
        )
        .background(TLColor.background)
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    MatchesRootView()
        .environment(AppEnvironment(modelContainer: AppEnvironment.makeModelContainer(inMemory: true)))
        .preferredColorScheme(.dark)
}
