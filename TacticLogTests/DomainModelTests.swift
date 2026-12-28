import Testing
import Foundation
@testable import TacticLog

struct FormationTests {
    @Test("Parses standard formation labels into lines")
    func parsesValidLabels() {
        #expect(Formation(label: "4-3-3")?.lines == [4, 3, 3])
        #expect(Formation(label: "4-2-3-1")?.lines == [4, 2, 3, 1])
        #expect(Formation(label: " 3-5-2 ")?.lines == [3, 5, 2])
    }

    @Test("Rejects labels that do not sum to ten outfield players")
    func rejectsInvalidSums() {
        let broken = Formation(label: "4-4-1")
        #expect(broken != nil)
        #expect(broken?.isStructured == false)
        #expect(broken?.rawLabel == "4-4-1")
    }

    @Test("Rejects empty labels entirely")
    func rejectsEmpty() {
        #expect(Formation(label: "") == nil)
        #expect(Formation(label: "   ") == nil)
    }

    @Test("All templates parse and sum to ten")
    func templatesAreValid() {
        for template in FormationTemplate.allCases {
            #expect(template.formation.isStructured, "\(template.rawValue) must be structured")
            #expect(template.lines.reduce(0, +) == 10)
        }
    }

    @Test("Reconstructs raw label from lines")
    func labelRoundTrip() {
        #expect(Formation(lines: [3, 4, 2, 1]).rawLabel == "3-4-2-1")
    }
}

struct MatchStatusTests {
    @Test("Display minute prefers elapsed time")
    func liveDisplay() {
        #expect(MatchStatus.live(minute: 60, elapsed: 64).displayMinute == "64'")
        #expect(MatchStatus.live(minute: 60, elapsed: nil).displayMinute == "60'")
        #expect(MatchStatus.halftime.displayMinute == "45+'")
        #expect(MatchStatus.finished.displayMinute == "FT")
        #expect(MatchStatus.scheduled.displayMinute == nil)
    }

    @Test("Halftime counts as live for badges")
    func liveFlags() {
        #expect(MatchStatus.live(minute: 10, elapsed: nil).isLive)
        #expect(MatchStatus.halftime.isLive)
        #expect(!MatchStatus.finished.isLive)
        #expect(MatchStatus.finished.isFinished)
    }
}

struct NormalizedPointTests {
    @Test("Coordinates clamp into the unit square")
    func clamping() {
        #expect(NormalizedPoint(x: 1.7, y: -0.4) == NormalizedPoint(x: 1, y: 0))
        #expect(NormalizedPoint(x: -100, y: 100) == NormalizedPoint(x: 0, y: 1))
    }

    @Test("Non-finite values fall back to center")
    func sanitization() {
        #expect(NormalizedPoint(x: .nan, y: .infinity) == NormalizedPoint.center)
    }

    @Test("Valid coordinates pass through untouched")
    func passThrough() {
        let point = NormalizedPoint(x: 0.42, y: 0.58)
        #expect(point.x == 0.42)
        #expect(point.y == 0.58)
    }
}
