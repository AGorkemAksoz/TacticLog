import Foundation

/// A single row in the unified match timeline.
/// The three item kinds are kept in distinct cases so the UI can always
/// distinguish official provider events from user-created content.
enum TimelineItem: Identifiable, Hashable {
    case matchEvent(MatchEvent)
    case observation(MatchNote)
    case snapshot(TacticalSnapshot)

    var id: String {
        switch self {
        case .matchEvent(let event): "event-\(event.id)"
        case .observation(let note): "note-\(note.id.uuidString)"
        case .snapshot(let snapshot): "snapshot-\(snapshot.id.uuidString)"
        }
    }

    /// Minute used for chronological ordering; nil sorts to the end.
    var minute: Int? {
        switch self {
        case .matchEvent(let event): event.minute
        case .observation(let note): note.minute
        case .snapshot(let snapshot): snapshot.minute
        }
    }

    /// Stoppage minutes (90+3 → 3). Providers send them separately from the
    /// regulation minute and the timeline must order by both.
    var addedTime: Int? {
        switch self {
        case .matchEvent(let event): event.addedTime
        case .observation(let note): note.addedTime
        case .snapshot(let snapshot): snapshot.addedTime
        }
    }

    var createdAt: Date {
        switch self {
        case .matchEvent(let event):
            // Provider events have no creation timestamp; minute is enough
            // for ordering, and createdAt only acts as a stable fallback.
            Date(timeIntervalSince1970: TimeInterval(event.minute ?? 0) * 60)
        case .observation(let note): note.createdAt
        case .snapshot(let snapshot): snapshot.createdAt
        }
    }
}

/// Ordering rules for the unified timeline.
/// Primary sort: minute ascending, then stoppage minutes ("90'" before
/// "90+3'"). Items without a minute (e.g. pre-match observations) are
/// grouped at the top. Ties inside the same instant break on a fixed kind
/// priority (event → snapshot → observation) so concurrent entries stay
/// stable, then on creation date.
enum TimelineSorter {
    enum Direction {
        case ascending
        case descending
    }

    static func sorted(_ items: [TimelineItem], direction: Direction = .ascending) -> [TimelineItem] {
        let result = items.sorted { lhs, rhs in
            switch (lhs.minute, rhs.minute) {
            case (let l?, let r?):
                if l != r { return l < r }
                let lAdded = lhs.addedTime ?? 0
                let rAdded = rhs.addedTime ?? 0
                if lAdded != rAdded { return lAdded < rAdded }
            case (nil, .some):
                return true
            case (.some, nil):
                return false
            case (nil, nil):
                break
            }
            let priority = kindPriority(lhs) < kindPriority(rhs)
            if kindPriority(lhs) != kindPriority(rhs) { return priority }
            return lhs.createdAt < rhs.createdAt
        }
        return direction == .ascending ? result : result.reversed()
    }

    private static func kindPriority(_ item: TimelineItem) -> Int {
        switch item {
        case .matchEvent: 0
        case .snapshot: 1
        case .observation: 2
        }
    }
}
