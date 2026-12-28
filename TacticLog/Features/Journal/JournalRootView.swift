import SwiftUI

/// My Journal tab (design 09): status segments, filter chips and journal
/// cards showing result, status and recorded content counts.
struct JournalRootView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var viewModel: JournalViewModel?

    var body: some View {
        NavigationStack {
            Group {
                if let viewModel {
                    JournalContentView(viewModel: viewModel)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(TLColor.background)
                }
            }
        }
        .task {
            if viewModel == nil {
                viewModel = JournalViewModel(repository: environment.journalRepository)
                await viewModel?.load()
            }
        }
    }
}

private struct JournalContentView: View {
    @Bindable var viewModel: JournalViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TLSpacing.md) {
                searchField
                TLSegmentedPicker(
                    options: JournalViewModel.StatusFilter.allCases,
                    title: { $0.rawValue },
                    selection: $viewModel.statusFilter
                )
                filterChips
                entryList
            }
            .padding(.horizontal, TLSpacing.md)
            .padding(.bottom, TLSpacing.lg)
        }
        .background(TLColor.background)
        .navigationTitle("My Journal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(TLColor.textSecondary)
            }
        }
        .refreshable { await viewModel.load() }
    }

    private var searchField: some View {
        HStack(spacing: TLSpacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(TLColor.textSecondary)
            TextField("Search analyses", text: $viewModel.searchText)
                .font(TLFont.body)
                .foregroundStyle(TLColor.textPrimary)
                .tint(TLColor.primary)
        }
        .padding(.horizontal, TLSpacing.sm)
        .frame(height: 42)
        .background(TLColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: TLShape.button, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: TLShape.button, style: .continuous)
                .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
        )
    }

    private var filterChips: some View {
        HStack(spacing: TLSpacing.xs) {
            ForEach(["Competition", "Team", "Date"], id: \.self) { filter in
                TLFilterChip(title: filter, isSelected: false, systemImage: "chevron.down") {}
            }
        }
        .opacity(0.6)
        .accessibilityLabel("Competition, team and date filters coming soon")
    }

    @ViewBuilder
    private var entryList: some View {
        if viewModel.visibleEntries.isEmpty {
            TLEmptyState(
                systemImage: "book.closed",
                title: "No analyses yet",
                message: "Open a match and tap Start Analysis to create your first journal entry."
            )
        } else {
            LazyVStack(spacing: TLSpacing.sm) {
                ForEach(viewModel.visibleEntries) { entry in
                    JournalEntryCard(entry: entry)
                }
            }
        }
    }
}

/// Journal row card from design 09.
struct JournalEntryCard: View {
    let entry: JournalEntry

    var body: some View {
        TLCard {
            VStack(alignment: .leading, spacing: TLSpacing.sm) {
                HStack {
                    Text("\(entry.matchInfo.competitionName) • \(entry.matchInfo.kickoffDate, format: .dateTime.day().month(.abbreviated))")
                        .font(TLFont.label)
                        .foregroundStyle(TLColor.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    statusBadge
                }
                HStack(spacing: TLSpacing.sm) {
                    Text(entry.matchInfo.homeTeamName)
                        .font(TLFont.bodySemiBold)
                        .foregroundStyle(TLColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Text("– –")
                        .font(TLFont.bodySemiBold)
                        .foregroundStyle(TLColor.textPrimary)
                        .padding(.horizontal, TLSpacing.sm)
                        .frame(height: 30)
                        .background(TLColor.secondarySurface)
                        .clipShape(RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous)
                                .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
                        )
                        .accessibilityHidden(true)
                    Text(entry.matchInfo.awayTeamName)
                        .font(TLFont.bodySemiBold)
                        .foregroundStyle(TLColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider().overlay(TLColor.divider)
                HStack(spacing: TLSpacing.xs) {
                    Image(systemName: "note.text")
                        .font(.system(size: 12))
                        .foregroundStyle(TLColor.primary)
                    Text("\(entry.noteCount) Observations • \(entry.snapshotCount) Snapshots")
                        .font(TLFont.captionMedium)
                        .foregroundStyle(TLColor.textSecondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TLColor.textSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if entry.journal.analysisStatus == .completed {
            TLTagChip(title: "Completed", systemImage: "checkmark", color: TLColor.primary)
        } else {
            TLTagChip(
                title: "In Progress",
                systemImage: "circle.dotted",
                color: TLColor.tertiary,
                background: TLColor.tertiarySubtle
            )
        }
    }
}
