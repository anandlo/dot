import Foundation
import XCTest

@testable import DotCore

/// A finished version's words are its own to edit. An edit stays on the named
/// version, survives a history round trip, and cannot touch the original or a
/// draft.
final class RewriteVersionEditTests: XCTestCase {
    private let original = "Send the report to Priya by 5 pm."
    private let concise = "Send Priya the report at 5 pm."
    private let formal = "Please send the report to Priya at 5 pm."

    private func card() -> RewriteCard {
        var card = RewriteCard(original: original, choices: RewriteStyle.builtIns)
        card.append(id: 1, style: .concise, text: concise)
        card.append(id: 2, style: .formal, text: formal)
        return card
    }

    func testAnEditChangesOnlyTheNamedVersion() {
        var card = card()
        let edited = "Send Priya the report by 17:00."
        XCTAssertTrue(card.editVersion(id: 1, text: edited))
        XCTAssertEqual(card.versions[1].text, edited, "the edit did not land on the named version")
        XCTAssertEqual(card.versions.map(\.id), [0, 1, 2])
        XCTAssertEqual(card.versions[0].text, original, "editing a rewrite changed the original")
        XCTAssertEqual(card.versions[2].text, formal, "editing one rewrite changed another")
        XCTAssertEqual(card.selectedVersionID, 2, "editing another version moved the selection")
    }

    func testAnEditRefusesTheOriginalAnUnknownIDAndAStreamingCard() {
        var card = card()
        XCTAssertFalse(card.editVersion(id: 0, text: "rewritten original"))
        XCTAssertFalse(card.editVersion(id: 99, text: "unknown"))
        XCTAssertEqual(card.versions.map(\.text), [original, concise, formal])

        card.phase = .rewriting(styleID: "concise", title: "Concise")
        XCTAssertFalse(card.editVersion(id: 1, text: "draft edit"), "a draft was edited as a version")
        XCTAssertEqual(card.versions[1].text, concise)
    }

    func testEditedWordsSurviveASnapshotAndHistoryRoundTrip() throws {
        var card = card()
        let edited = "Send Priya the report by 17:00."
        XCTAssertTrue(card.editVersion(id: 2, text: edited))
        card.select(versionID: 2)
        let snapshot = try XCTUnwrap(RewriteSnapshot(card: card))
        XCTAssertEqual(snapshot.versions.map(\.text), [concise, edited])
        XCTAssertEqual(snapshot.selectedVersionID, 2)

        let data = try JSONEncoder().encode(snapshot)
        let restored = try JSONDecoder().decode(RewriteSnapshot.self, from: data)
        XCTAssertEqual(restored.versions.map(\.text), [concise, edited])
        XCTAssertEqual(restored.versions.last?.styleID, "formal")
        XCTAssertEqual(restored.selectedVersionID, 2)
    }

    func testAnEditAddsNoPersistenceKeysAndLegacyJSONStillDecodes() throws {
        var card = card()
        XCTAssertTrue(card.editVersion(id: 1, text: "Edited words."))
        let data = try JSONEncoder().encode(card.versions[1])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("last"), "an edit introduced a new persistence field")

        let legacy = #"""
        {"selectedVersionID":1,"versions":[
          {"id":1,"style":"concise","title":"Concise","text":"first","ordinal":1},
          {"id":2,"style":"formal","title":"Professional","text":"second","ordinal":1}
        ]}
        """#
        let saved = try JSONDecoder().decode(RewriteSnapshot.self, from: Data(legacy.utf8))
        XCTAssertEqual(saved.versions.map(\.text), ["first", "second"])
        XCTAssertEqual(saved.selectedVersionID, 1)
    }
}
