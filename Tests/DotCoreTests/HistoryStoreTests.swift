import Foundation
import XCTest

@testable import DotCore

/// The history file, and the age the palette shows beside a transcript.
///
/// The file has two shapes in the world: the list of strings every earlier
/// build wrote, and the list of entries with dates that the palette needs.
/// Both have to load, and an entry that was already there must keep the date it
/// was first given.
final class HistoryStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var url: URL { directory.appendingPathComponent("history.json") }

    func testAFileOfStringsStillLoads() throws {
        try #"["newest", "middle", "oldest"]"#
            .write(to: url, atomically: true, encoding: .utf8)

        let entries = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(entries.map(\.text), ["newest", "middle", "oldest"])
        // The age is not known for a file written before dates were kept, and
        // the palette says nothing rather than inventing one.
        XCTAssertTrue(entries.allSatisfy { $0.addedAt == nil })
        XCTAssertEqual(HistoryStore.load(from: url), ["newest", "middle", "oldest"])
    }

    func testEntriesRoundTripWithTheirDates() throws {
        let date = Date(timeIntervalSinceReferenceDate: 123_456)
        let entries = [
            HistoryStore.Entry(text: "first", addedAt: date),
            HistoryStore.Entry(text: "second", addedAt: date.addingTimeInterval(60)),
        ]
        HistoryStore.saveEntries(entries, to: url)
        XCTAssertEqual(HistoryStore.loadEntries(from: url), entries)
    }

    func testABrokenFileIsAnEmptyHistoryRatherThanAFailure() throws {
        try "not json".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertTrue(HistoryStore.loadEntries(from: url).isEmpty)
        XCTAssertTrue(HistoryStore.load(from: url).isEmpty)
        XCTAssertTrue(HistoryStore.loadEntries(from: directory.appendingPathComponent("missing.json")).isEmpty)
    }

    func testAddingPutsTheNewestFirstAndMovesACopy() {
        let early = Date(timeIntervalSinceReferenceDate: 1_000)
        let late = Date(timeIntervalSinceReferenceDate: 2_000)
        var entries: [HistoryStore.Entry] = []
        entries = HistoryStore.adding("one", at: early, to: entries)
        entries = HistoryStore.adding("two", at: late, to: entries)
        XCTAssertEqual(entries.map(\.text), ["two", "one"])

        // The same words again are not stored twice, and the date is when they
        // were first heard.
        entries = HistoryStore.adding("one", at: late.addingTimeInterval(500), to: entries)
        XCTAssertEqual(entries.map(\.text), ["one", "two"])
        XCTAssertEqual(entries.first?.addedAt, early)
    }

    func testAddingNothingChangesNothing() {
        let entries = [HistoryStore.Entry(text: "one", addedAt: Date())]
        XCTAssertEqual(HistoryStore.adding("   ", at: Date(), to: entries), entries)
    }

    func testTheHistoryKeepsItsLimit() {
        var entries: [HistoryStore.Entry] = []
        for index in 0..<(HistoryStore.limit + 5) {
            entries = HistoryStore.adding(
                "item \(index)",
                at: Date(timeIntervalSinceReferenceDate: Double(index)),
                to: entries
            )
        }
        XCTAssertEqual(entries.count, HistoryStore.limit)
        XCTAssertEqual(entries.first?.text, "item \(HistoryStore.limit + 4)")

        HistoryStore.saveEntries(entries, to: url)
        XCTAssertEqual(HistoryStore.loadEntries(from: url).count, HistoryStore.limit)
    }

    func testSavingTextKeepsTheDatesTheFileAlreadyHas() throws {
        let date = Date(timeIntervalSinceReferenceDate: 5_000)
        HistoryStore.saveEntries([HistoryStore.Entry(text: "known", addedAt: date)], to: url)

        // A caller that only has strings must not reset the age of a transcript
        // that is already stored.
        HistoryStore.save(["known", "new"], to: url)
        let entries = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(entries.map(\.text), ["known", "new"])
        XCTAssertEqual(entries.first?.addedAt, date)
        XCTAssertNotNil(entries.last?.addedAt)
    }

    // MARK: - Versions kept with an entry

    private func version(
        _ id: Int,
        _ text: String,
        style: String = "concise",
        title: String = "Concise",
        ordinal: Int = 1
    ) -> RewriteVersion {
        RewriteVersion(
            id: id,
            origin: .style(style),
            title: title,
            text: text,
            ordinal: ordinal
        )
    }

    private func json(_ entries: [HistoryStore.Entry]) throws -> String {
        let data = try JSONEncoder().encode(entries)
        return String(decoding: data, as: UTF8.self)
    }

    func testVersionsAndTheSelectionRoundTripWithTheEntry() throws {
        let date = Date(timeIntervalSinceReferenceDate: 9_000)
        let saved = RewriteSnapshot(
            versions: [
                version(1, "Send Priya the report."),
                version(4, "Please send the report.", style: "formal", title: "Professional", ordinal: 1),
            ],
            selectedVersionID: 4
        )
        let entries = [HistoryStore.Entry(text: "Send the report.", addedAt: date, rewrite: saved)]
        HistoryStore.saveEntries(entries, to: url)

        let loaded = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(loaded, entries)
        XCTAssertEqual(loaded.first?.rewrite?.versions.map(\.id), [1, 4])
        XCTAssertEqual(loaded.first?.rewrite?.selectedVersionID, 4)
        XCTAssertEqual(loaded.first?.rewrite?.versions.first?.ordinal, 1)
    }

    /// A file written before verdicts were removed still loads every version,
    /// and a later save does not carry those keys forward.
    func testLegacyWarningKeysLoadAndAreNotWrittenBack() throws {
        let file = #"""
        [{"text":"legacy","addedAt":0,"rewrite":{"selectedVersionID":4,"versions":[
          {"id":1,"style":"concise","title":"Concise","text":"short","ordinal":1,
           "warning":"A name may have changed"},
          {"id":4,"style":"formal","title":"Professional","text":"longer","ordinal":1,
           "warning":null}
        ]}}]
        """#
        try file.write(to: url, atomically: true, encoding: .utf8)

        let loaded = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(loaded.map(\.text), ["legacy"])
        XCTAssertEqual(loaded.first?.rewrite?.versions.map(\.id), [1, 4])
        XCTAssertEqual(loaded.first?.rewrite?.versions.map(\.text), ["short", "longer"])
        XCTAssertEqual(loaded.first?.rewrite?.versions.map(\.styleID), ["concise", "formal"])
        XCTAssertEqual(loaded.first?.rewrite?.selectedVersionID, 4)

        HistoryStore.saveEntries(loaded, to: url)
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(written.contains("warning"), "the legacy verdict was written back: \(written)")
    }

    /// Only versions and the selection are written. A card's draft, its phase,
    /// where a version was delivered and the insertion anchor are states of one
    /// take, not versions of a transcript.
    func testTheFileHoldsNoDeliveryStateOrDraft() throws {
        let saved = RewriteSnapshot(versions: [version(1, "Shorter words.")], selectedVersionID: 1)
        let text = try json([HistoryStore.Entry(text: "Some words.", rewrite: saved)])
        XCTAssertTrue(text.contains("\"versions\""))
        XCTAssertTrue(text.contains("\"selectedVersionID\""))
        for absent in ["draft", "phase", "destination", "anchor", "insertedText"] {
            XCTAssertFalse(text.contains(absent), "the file carried \(absent): \(text)")
        }
    }

    func testATranscriptWithoutVersionsLoadsAsBefore() throws {
        try #"[{"text":"just words","addedAt":0}]"#
            .write(to: url, atomically: true, encoding: .utf8)
        let entries = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(entries.map(\.text), ["just words"])
        XCTAssertNotNil(entries.first?.addedAt)
        XCTAssertNil(entries.first?.rewrite)
    }

    /// A newer build's payload that this one cannot read costs the entry its
    /// versions, never its transcript, and never its neighbours.
    func testAMalformedRewritePayloadKeepsTheTranscriptAndNeighbours() throws {
        let file = #"""
        [
          {"text":"before","addedAt":0},
          {"text":"bad payload","rewrite":"not a snapshot"},
          {"text":"good","rewrite":{"selectedVersionID":2,"versions":[
            {"id":1,"style":"concise","title":"Concise","text":"short","ordinal":1},
            {"id":2,"style":"formal","title":"Professional","text":"longer","ordinal":1}
          ]}},
          "legacy",
          {"text":"unreadable versions","rewrite":{"versions":[{"style":"concise"}]}},
          {"text":"after","addedAt":0}
        ]
        """#
        try file.write(to: url, atomically: true, encoding: .utf8)
        let entries = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(
            entries.map(\.text),
            ["before", "bad payload", "good", "legacy", "unreadable versions", "after"],
            "an entry or its neighbours were discarded"
        )
        XCTAssertNil(entries[1].rewrite)
        XCTAssertEqual(entries[2].rewrite?.versions.map(\.text), ["short", "longer"])
        XCTAssertEqual(entries[2].rewrite?.selectedVersionID, 2)
        XCTAssertNil(entries[4].rewrite)
    }

    /// One version record that cannot be read must not cost the others, and a
    /// record whose id is impossible keeps its words under a safe id.
    func testAnImpossibleVersionIDKeepsItsWordsAndCannotOverflowTheNextID() throws {
        let file = #"""
        [
          {"text":"words","rewrite":{"selectedVersionID":9223372036854775807,"versions":[
            {"id":9223372036854775807,"style":"gone","title":"Removed style","text":"first","ordinal":3,"warning":"Review this."},
            {"id":-4,"style":"gone","title":"Removed style","text":"second","ordinal":4},
            {"id":1,"style":"concise","title":"Concise","text":"third","ordinal":1},
            {"style":"concise","text":""},
            {"id":"not a number","style":"concise","title":"Concise","text":"fourth"}
          ]}}
        ]
        """#
        try file.write(to: url, atomically: true, encoding: .utf8)
        let entry = try XCTUnwrap(HistoryStore.loadEntries(from: url).first)
        let saved = try XCTUnwrap(entry.rewrite)
        XCTAssertEqual(saved.versions.map(\.text), ["first", "second", "third", "fourth"])
        // The readable id keeps itself; the impossible ones are given the ids
        // above it, in the order they were written. Navigation follows the
        // list, not the numbers.
        XCTAssertEqual(saved.versions.map(\.id), [2, 3, 1, 4])
        XCTAssertEqual(Set(saved.versions.map(\.id)).count, 4, "two versions shared an id")
        XCTAssertTrue(saved.versions.allSatisfy { $0.id > 0 })
        XCTAssertEqual(saved.nextVersionID, 5)
        XCTAssertEqual(saved.selectedVersionID, 0, "an impossible selection did not fall back to the original")
        XCTAssertEqual(saved.versions.first?.title, "Removed style")
        XCTAssertEqual(saved.versions.first?.ordinal, 3)
        XCTAssertEqual(saved.versions.first?.styleID, "gone")
        XCTAssertLessThanOrEqual(saved.nextVersionID, RewriteSnapshot.maximumVersionID + 1)
    }

    func testAddingTheSameTextKeepsTheSavedVersionsAndDate() throws {
        let date = Date(timeIntervalSinceReferenceDate: 1_234)
        let saved = RewriteSnapshot(versions: [version(2, "Shorter.")], selectedVersionID: 2)
        let entries = [HistoryStore.Entry(text: "same words", addedAt: date, rewrite: saved)]

        let added = HistoryStore.adding(
            "same words",
            at: date.addingTimeInterval(86_400),
            to: entries
        )
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.addedAt, date)
        XCTAssertEqual(added.first?.rewrite, saved)
    }

    func testSavingTextKeepsTheSavedVersions() throws {
        let saved = RewriteSnapshot(versions: [version(1, "Shorter.")], selectedVersionID: 1)
        HistoryStore.saveEntries([HistoryStore.Entry(text: "known", rewrite: saved)], to: url)
        HistoryStore.save(["known", "new"], to: url)
        let entries = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(entries.first?.rewrite, saved)
        XCTAssertNil(entries.last?.rewrite)
    }

    func testAHundredEntriesKeepTheirVersions() throws {
        let entries = (0 ..< 100).map { index in
            HistoryStore.Entry(
                text: "transcript \(index)",
                addedAt: Date(timeIntervalSinceReferenceDate: Double(index)),
                rewrite: RewriteSnapshot(
                    versions: [version(1, "short \(index)")],
                    selectedVersionID: 1
                )
            )
        }
        HistoryStore.saveEntries(entries, to: url, limit: 100)
        let loaded = HistoryStore.loadEntries(from: url, limit: 100)
        XCTAssertEqual(loaded.count, 100)
        XCTAssertEqual(loaded.map(\.text), entries.map(\.text))
        XCTAssertEqual(loaded.map(\.rewrite), entries.map(\.rewrite))
    }

    // MARK: - The persistence seam

    func testStoringAttachesVersionsOnlyToTheMatchingEntry() {
        let entries = [
            HistoryStore.Entry(text: "first"),
            HistoryStore.Entry(text: "second", addedAt: Date(timeIntervalSinceReferenceDate: 5)),
        ]
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        let updated = HistoryStore.storing(saved, for: "second", near: nil, in: entries)
        XCTAssertEqual(updated?.count, 2)
        XCTAssertNil(updated?.first?.rewrite)
        XCTAssertEqual(updated?[1].rewrite, saved)
        XCTAssertEqual(updated?[1].addedAt, entries[1].addedAt, "storing also rewrote the date")
        XCTAssertEqual(entries[1].rewrite, nil, "the input was mutated")
    }

    func testStoringWritesNothingWhenThereIsNothingNew() {
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        let entries = [HistoryStore.Entry(text: "words", rewrite: saved)]
        XCTAssertNil(HistoryStore.storing(saved, for: "words", near: nil, in: entries), "an unchanged snapshot was written")
        XCTAssertNil(HistoryStore.storing(nil, for: "words", near: nil, in: entries))
        XCTAssertNil(
            HistoryStore.storing(RewriteSnapshot(versions: [], selectedVersionID: 0), for: "words", near: nil, in: entries),
            "an empty snapshot was written"
        )
    }

    /// A cleared history, a trimmed one, and a row that was never there must not
    /// come back with versions attached.
    func testStoringCannotResurrectARemovedEntryOrAttachElsewhere() {
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        XCTAssertNil(HistoryStore.storing(saved, for: "words", near: nil, in: []))
        XCTAssertNil(HistoryStore.storing(saved, for: "words", near: nil, in: [HistoryStore.Entry(text: "different")]))
        XCTAssertNil(HistoryStore.storing(saved, for: "  ", near: nil, in: [HistoryStore.Entry(text: "words")]))
    }

    /// The card's original is the text it was built from; trimming the card
    /// must still find the entry the history wrote.
    func testStoringMatchesTheEntryThroughSurroundingWhitespace() {
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        let entries = [HistoryStore.Entry(text: "words")]
        let updated = HistoryStore.storing(saved, for: " words\n", near: nil, in: entries)
        XCTAssertEqual(updated?.first?.rewrite, saved)
    }

    // MARK: - The card's snapshot

    func testAStreamingCardHasNothingToSave() {
        var card = RewriteCard(original: "words", choices: RewriteStyle.builtIns)
        XCTAssertNil(RewriteSnapshot(card: card), "a card with no version was saved")

        card.phase = .rewriting(styleID: "concise", title: "Concise")
        card.draft = "shor"
        XCTAssertNil(RewriteSnapshot(card: card), "a streaming draft was saved")

        card.phase = .offered
        card.append(id: 1, style: .concise, text: "short")
        let saved = RewriteSnapshot(card: card)
        XCTAssertEqual(saved?.versions.map(\.id), [1])
        XCTAssertEqual(saved?.selectedVersionID, 1)
        XCTAssertEqual(saved?.versions.first?.styleID, "concise")
    }

    // MARK: - An inline edit of one entry

    func testUpdatingReplacesTheOneEntryAndKeepsItsDateAndPlace() {
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        let date = Date(timeIntervalSinceReferenceDate: 42)
        let entries = [
            HistoryStore.Entry(text: "newest"),
            HistoryStore.Entry(text: "words", addedAt: date, rewrite: saved),
            HistoryStore.Entry(text: "oldest"),
        ]
        let updated = HistoryStore.updating("edited words", from: "words", near: nil, in: entries)
        XCTAssertEqual(updated?.map(\.text), ["newest", "edited words", "oldest"])
        XCTAssertEqual(updated?[1].addedAt, date)
        XCTAssertNil(updated?[1].rewrite, "the versions built on the old words were kept")
        XCTAssertEqual(entries[1].text, "words", "the input was mutated")
    }

    func testUpdatingAnEmptyOrUnchangedTextWritesNothing() {
        let entries = [HistoryStore.Entry(text: "words")]
        XCTAssertNil(HistoryStore.updating("", from: "words", near: nil, in: entries))
        XCTAssertNil(HistoryStore.updating("  \n", from: "words", near: nil, in: entries))
        XCTAssertNil(HistoryStore.updating(" words ", from: "words", near: nil, in: entries), "an unchanged text scheduled a write")
        XCTAssertNil(HistoryStore.updating("edited", from: "gone", near: nil, in: entries), "a removed entry came back")
        XCTAssertNil(HistoryStore.updating("edited", from: "words", near: nil, in: []))
    }

    func testUpdatingToAnotherEntrysTextDeletesNothing() {
        let first = Date(timeIntervalSinceReferenceDate: 2)
        let second = Date(timeIntervalSinceReferenceDate: 1)
        let entries = [
            HistoryStore.Entry(text: "same", addedAt: first),
            HistoryStore.Entry(text: "words", addedAt: second),
        ]
        let updated = HistoryStore.updating("same", from: "words", near: nil, in: entries)
        XCTAssertEqual(updated?.map(\.text), ["same", "same"])
        XCTAssertEqual(updated?.map(\.addedAt), [first, second])
    }

    func testIndexKeepsAValidHintWhoseWordsStillMatch() {
        let entries = [
            HistoryStore.Entry(text: "same"),
            HistoryStore.Entry(text: "other"),
            HistoryStore.Entry(text: "same"),
        ]
        XCTAssertEqual(HistoryStore.index(of: "same", near: 2, in: entries), 2)
        XCTAssertEqual(HistoryStore.index(of: " same\n", near: 0, in: entries), 0)
    }

    func testIndexFallsBackToTheWordsWhenTheHintIsStaleOrMissing() {
        let entries = [
            HistoryStore.Entry(text: "same"),
            HistoryStore.Entry(text: "other"),
        ]
        XCTAssertEqual(HistoryStore.index(of: "other", near: 0, in: entries), 1)
        XCTAssertEqual(HistoryStore.index(of: "other", near: 9, in: entries), 1)
        XCTAssertEqual(HistoryStore.index(of: "other", near: -1, in: entries), 1)
        XCTAssertEqual(HistoryStore.index(of: "same", near: nil, in: entries), 0)
        XCTAssertNil(HistoryStore.index(of: "gone", near: 0, in: entries))
        XCTAssertNil(HistoryStore.index(of: "gone", near: nil, in: []))
    }

    /// Two entries hold the same words: the hint names the take's own entry,
    /// so an edit replaces it and leaves the other one alone.
    func testUpdatingWithAHintEditsTheTakesOwnEntry() {
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        let newer = Date(timeIntervalSinceReferenceDate: 2)
        let older = Date(timeIntervalSinceReferenceDate: 1)
        let entries = [
            HistoryStore.Entry(text: "same", addedAt: newer, rewrite: saved),
            HistoryStore.Entry(text: "same", addedAt: older),
        ]
        let updated = HistoryStore.updating("edited", from: "same", near: 1, in: entries)
        XCTAssertEqual(updated?.map(\.text), ["same", "edited"])
        XCTAssertEqual(updated?[0].addedAt, newer)
        XCTAssertEqual(updated?[0].rewrite, saved, "the other entry's versions were cleared")
        XCTAssertEqual(updated?[1].addedAt, older)
        XCTAssertNil(updated?[1].rewrite)
    }

    func testStoringWithAHintAttachesToTheTakesOwnEntry() {
        let saved = RewriteSnapshot(versions: [version(1, "short")], selectedVersionID: 1)
        let other = RewriteSnapshot(versions: [version(1, "other")], selectedVersionID: 1)
        let entries = [
            HistoryStore.Entry(text: "same", rewrite: other),
            HistoryStore.Entry(text: "same"),
        ]
        let updated = HistoryStore.storing(saved, for: "same", near: 1, in: entries)
        XCTAssertEqual(updated?[0].rewrite, other, "the other entry's versions were replaced")
        XCTAssertEqual(updated?[1].rewrite, saved)
        let stale = HistoryStore.storing(saved, for: "same", near: 5, in: entries)
        XCTAssertEqual(stale?[0].rewrite, saved, "a hint out of range did not fall back to the words")
    }

    /// A file an older build wrote still loads and is written back in the same
    /// shape, with the edited entry in it.
    func testAnOldStyleFileLoadsAndKeepsItsFormatAfterAnEdit() throws {
        try #"["words", "older"]"#.write(to: url, atomically: true, encoding: .utf8)
        let entries = HistoryStore.loadEntries(from: url)
        let updated = try XCTUnwrap(HistoryStore.updating("edited", from: "words", near: nil, in: entries))
        HistoryStore.saveEntries(updated, to: url)
        let loaded = HistoryStore.loadEntries(from: url)
        XCTAssertEqual(loaded.map(\.text), ["edited", "older"])
        XCTAssertEqual(loaded.map(\.addedAt), [nil, nil])
        let data = try Data(contentsOf: url)
        XCTAssertEqual(HistoryStore.decodeEntries(data).map(\.text), ["edited", "older"])
    }

    func testSaveEntriesAsyncFlushAndDrainPersistEntries() async {
        let first = [HistoryStore.Entry(text: "async first")]
        HistoryStore.saveEntriesAsync(first, to: url)
        HistoryStore.flush()
        XCTAssertEqual(HistoryStore.loadEntries(from: url).map(\.text), ["async first"])

        let second = [HistoryStore.Entry(text: "async drained"), HistoryStore.Entry(text: "async first")]
        HistoryStore.saveEntriesAsync(second, to: url)
        await HistoryStore.drain()
        XCTAssertEqual(HistoryStore.loadEntries(from: url).map(\.text), ["async drained", "async first"])
    }
}
