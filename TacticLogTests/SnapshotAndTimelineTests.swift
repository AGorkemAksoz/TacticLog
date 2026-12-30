import Testing
import Foundation
@testable import TacticLog

struct SnapshotPayloadCodableTests {
    @Test("Full payload with every annotation kind round-trips through JSON")
    func roundTrip() throws {
        let payload = SnapshotPayload(
            formationLabel: "4-3-3",
            players: [
                PlacedPlayer(playerId: 1, shirtNumber: 1, name: "Raya", position: NormalizedPoint(x: 0.5, y: 0.95)),
                PlacedPlayer(playerId: 7, shirtNumber: 7, name: "Saka", position: NormalizedPoint(x: 0.88, y: 0.35)),
            ],
            annotations: [
                .arrow(kind: .pass, points: [NormalizedPoint(x: 0.3, y: 0.6), NormalizedPoint(x: 0.6, y: 0.4)], colorHex: 0x35D07F),
                .arrow(kind: .run, points: [NormalizedPoint(x: 0.2, y: 0.5), NormalizedPoint(x: 0.35, y: 0.25), NormalizedPoint(x: 0.55, y: 0.15)], colorHex: nil),
                .zone(shape: .rectangle, points: [NormalizedPoint(x: 0.05, y: 0.1), NormalizedPoint(x: 0.45, y: 0.4)], label: "Pressing trap"),
                .highlight(shape: .ellipse, points: [NormalizedPoint(x: 0.4, y: 0.45), NormalizedPoint(x: 0.6, y: 0.55)], colorHex: 0xF5B942),
            ]
        )

        let data = try JSONEncoder.tacticLog.encode(payload)
        let decoded = try JSONDecoder.tacticLog.decode(SnapshotPayload.self, from: data)

        #expect(decoded == payload)
        #expect(decoded.schemaVersion == SnapshotPayload.currentSchemaVersion)
        #expect(decoded.players.count == 2)
        #expect(decoded.players[1].position == NormalizedPoint(x: 0.88, y: 0.35))
    }

    @Test("Empty payload serializes and restores")
    func emptyPayload() throws {
        let payload = SnapshotPayload(formationLabel: nil, players: [], annotations: [])
        let data = try JSONEncoder.tacticLog.encode(payload)
        let decoded = try JSONDecoder.tacticLog.decode(SnapshotPayload.self, from: data)
        #expect(decoded == payload)
    }
}

struct TimelineSorterTests {
    private func journal() -> MatchJournal {
        MatchJournal(userId: UUID(), fixtureId: 1)
    }

    private func note(minute: Int?, content: String = "note") -> MatchNote {
        MatchNote(journalId: journal().id, minute: minute, category: .general, content: content)
    }

    private func event(id: Int, minute: Int?, addedTime: Int? = nil) -> MatchEvent {
        MatchEvent(id: id, minute: minute, type: .goal, teamSide: .home, primaryPlayerName: nil, detail: nil)
    }

    @Test("Stoppage items sort after the base minute, by stoppage minutes")
    func stoppageOrdering() {
        // A 90+3 goal must never sort before a 90' card: the two arrive as
        // (90, nil) and (90, 3), so the sorter compares (minute, addedTime).
        let items: [TimelineItem] = [
            .matchEvent(MatchEvent(id: 1, minute: 90, addedTime: 3, type: .goal, teamSide: .home,
                                   primaryPlayerName: nil, detail: nil)),
            .matchEvent(MatchEvent(id: 2, minute: 90, type: .cardYellow, teamSide: .away,
                                   primaryPlayerName: nil, detail: nil)),
            .matchEvent(MatchEvent(id: 3, minute: 88, type: .goal, teamSide: .home,
                                   primaryPlayerName: nil, detail: nil)),
            .observation(MatchNote(journalId: journal().id, minute: 90, addedTime: 1,
                                   category: .general, content: "n")),
        ]
        let sorted = TimelineSorter.sorted(items)
        #expect(sorted.map(\.minute) == [88, 90, 90, 90])
        #expect(sorted.map(\.addedTime) == [nil, nil, 1, 3],
                "within 90 the order is 90', 90+1, 90+3")
        switch (sorted[1], sorted[2], sorted[3]) {
        case (.matchEvent(let base), .observation, .matchEvent(let stoppage)):
            #expect(base.addedTime == nil && stoppage.addedTime == 3)
        default:
            Issue.record("Unexpected stoppage-time ordering")
        }
    }

    @Test("Snapshot stoppage minutes order like every other item kind")
    func snapshotStoppageOrdering() {
        // A board saved at 90+5 is (minute 90, addedTime 5). The sorter must
        // read TacticalSnapshot.addedTime — ignoring it would interleave the
        // snapshot at 90+0, ahead of a real 90+2 goal.
        let snapshot = TacticalSnapshot(
            journalId: journal().id,
            teamSide: .home,
            minute: 90,
            addedTime: 5,
            phase: .inPossession,
            payload: SnapshotPayload(formationLabel: nil, players: [], annotations: [])
        )
        let items: [TimelineItem] = [
            .snapshot(snapshot),
            .matchEvent(MatchEvent(id: 1, minute: 90, addedTime: 2, type: .goal, teamSide: .home,
                                   primaryPlayerName: nil, detail: nil)),
        ]
        let sorted = TimelineSorter.sorted(items)
        #expect(sorted.map(\.addedTime) == [2, 5], "90'2 event sorts before the 90+5 snapshot")
    }

    @Test("Items sort by minute ascending")
    func ascending() {        let items: [TimelineItem] = [
            .matchEvent(event(id: 1, minute: 61)),
            .observation(note(minute: 14)),
            .matchEvent(event(id: 2, minute: 22)),
        ]
        let sorted = TimelineSorter.sorted(items)
        #expect(sorted.compactMap(\.minute) == [14, 22, 61])
    }

    @Test("Descending reverses the chronological order")
    func descending() {
        let items: [TimelineItem] = [
            .matchEvent(event(id: 1, minute: 5)),
            .observation(note(minute: 30)),
        ]
        let sorted = TimelineSorter.sorted(items, direction: .descending)
        #expect(sorted.compactMap(\.minute) == [30, 5])
    }

    @Test("Minute-less items group at the top")
    func minutelessFirst() {
        let items: [TimelineItem] = [
            .matchEvent(event(id: 1, minute: 10)),
            .observation(note(minute: nil)),
        ]
        let sorted = TimelineSorter.sorted(items)
        #expect(sorted.first?.minute == nil)
    }

    @Test("Same-minute ties break on kind priority: event, snapshot, observation")
    func deterministicTieBreak() {
        let snapshot = TacticalSnapshot(
            journalId: journal().id,
            teamSide: .home,
            minute: 34,
            phase: .inPossession,
            payload: SnapshotPayload(formationLabel: nil, players: [], annotations: [])
        )
        let items: [TimelineItem] = [
            .observation(note(minute: 34)),
            .matchEvent(event(id: 9, minute: 34)),
            .snapshot(snapshot),
        ]
        let sorted = TimelineSorter.sorted(items)
        switch (sorted[0], sorted[1], sorted[2]) {
        case (.matchEvent, .snapshot, .observation):
            break
        default:
            Issue.record("Unexpected tie-break order: \(sorted.map(\.id))")
        }
    }
}
