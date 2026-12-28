import Foundation

/// A formation such as "4-3-3", stored as positional line counts.
/// Provider formation strings are parsed into this value; unparsable
/// strings are kept as `rawLabel` with nil lines so the UI can show the
/// label without pretending to understand the structure.
struct Formation: Hashable {
    /// Counts per line from GK outward, e.g. [4, 3, 3] for 4-3-3.
    let lines: [Int]
    let rawLabel: String

    init?(label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "-").compactMap { Int($0) }
        if parts.count >= 2, parts.reduce(0, +) == 10 {
            self.lines = parts
        } else {
            self.lines = []
        }
        self.rawLabel = trimmed
    }

    init(lines: [Int]) {
        self.lines = lines
        self.rawLabel = lines.map(String.init).joined(separator: "-")
    }

    /// True when the structure was understood (sums to 10 outfield+GK lines).
    var isStructured: Bool { !lines.isEmpty }
}

/// The formation templates the Tactical Board can generate initially.
enum FormationTemplate: String, CaseIterable, Identifiable {
    case formation433 = "4-3-3"
    case formation4231 = "4-2-3-1"
    case formation442 = "4-4-2"
    case formation352 = "3-5-2"
    case formation343 = "3-4-3"
    case formation325 = "3-2-5"
    case formation3421 = "3-4-2-1"
    case formation4141 = "4-1-4-1"

    var id: String { rawValue }

    var formation: Formation { Formation(lines: lines) }

    var lines: [Int] {
        rawValue.split(separator: "-").compactMap { Int($0) }
    }
}
