import Foundation

/// My Journal tab: the user's personal analysis archive.
@MainActor
@Observable
final class JournalViewModel {
    enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case inProgress = "In Progress"
        case completed = "Completed"

        var id: String { rawValue }
    }

    private(set) var entries: [JournalEntry] = []
    private(set) var isLoading = false
    var errorMessage: String?

    var statusFilter: StatusFilter = .all {
        didSet { Task { await load() } }
    }
    var searchText = ""

    private let repository: any JournalRepository

    init(repository: any JournalRepository) {
        self.repository = repository
    }

    var visibleEntries: [JournalEntry] {
        entries.filter { entry in
            switch statusFilter {
            case .all: break
            case .inProgress:
                guard entry.journal.analysisStatus == .inProgress else { return false }
            case .completed:
                guard entry.journal.analysisStatus == .completed else { return false }
            }
            if !searchText.isEmpty {
                let haystack = "\(entry.matchInfo.homeTeamName) \(entry.matchInfo.awayTeamName) \(entry.matchInfo.competitionName)"
                    .lowercased()
                guard haystack.contains(searchText.lowercased()) else { return false }
            }
            return true
        }
    }

    func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            entries = try await repository.allEntries()
        } catch {
            errorMessage = "Could not load your journal."
        }
    }
}
