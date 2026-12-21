import AppKit
import DotCore
import Foundation
import XCTest

@testable import Dot

/// Inline edits made on the card reach the history entry the take owns.
///
/// The delegate is real and offscreen: the take opens from the history the way
/// a click on a row does, and the rewrite layer runs on a spy runner so no
/// socket is opened and no window is ordered on screen.
@MainActor
final class InlineEditHistoryTests: XCTestCase {
    private let original = "Send the report to Priya by 5 pm, and don't forget the appendix."
    private let edited = "Send the report to Priya by 17:00."
    private let rewritten = "Send Priya the report by 17:00."
    private let versionEdited = "Send Priya the report by 5 pm tomorrow."
    private let addedAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("InlineEditHistoryTests-\(UUID().uuidString)", isDirectory: true)

    private var historyURL: URL { folder.appendingPathComponent("history.json") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let stream: RewriteStreamSpy
    }

    private func makeRig(
        history entries: [HistoryStore.Entry],
        rewriteEnabled: Bool = true
    ) -> Rig {
        if !entries.isEmpty {
            HistoryStore.saveEntries(entries, to: historyURL, limit: 100)
        }
        let stream = RewriteStreamSpy(deltas: [rewritten])
        let factory = RewriteFactorySpy(provider: stream)
        let runner = RewriteRunner(
            factory: factory,
            textFields: FakeTextFieldAccess(document: original),
            copy: { _ in },
            sendPasteCommand: { false },
            frontmost: { 42 },
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 0.2)
        )
        var config = DotConfig.default
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        config.assistant.rewrite.enabled = rewriteEnabled
        config.historyLimit = 100
        let hud = HUD(offscreen: true)
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: historyURL,
            readsStoredConfiguration: false,
            configuration: config,
            textFields: FakeTextFieldAccess(document: original),
            copyToClipboard: { _ in }
        )
        delegate.suppressMenuRefreshForTesting(true)
        delegate.setRewriteRunnerForTesting(runner)
        delegate.installHUDActions()
        return Rig(delegate: delegate, hud: hud, stream: stream)
    }

    private func beginOriginalEdit(_ rig: Rig) -> InlineEditTarget {
        let target = InlineEditTarget.original(transcript: rig.hud.transcriptIdentity)
        let began = rig.hud.actions.beginInlineEdit?(target) ?? false
        XCTAssertTrue(began, "the card refused to begin inline editing")
        return target
    }

    private func type(_ rig: Rig, _ target: InlineEditTarget, _ text: String) {
        rig.hud.actions.updateTranscript?(target, text)
    }

    private func waitUntil(
        _ message: String,
        timeout: TimeInterval = 6,
        predicate: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    /// A keystroke is the history the card and the menu read at once, before
    /// any file is touched.
    func testAnOriginalEditUpdatesTheInMemoryHistoryAtOnce() {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)

        XCTAssertEqual(rig.delegate.historyTextsForTesting, [edited])
        XCTAssertEqual(rig.delegate.lastTranscriptForTesting, edited)
    }

    /// Ending the edit writes the words to the file with the entry's date kept.
    func testEndingTheEditWritesTheEditedOriginalToDisk() async {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)
        rig.hud.endInlineEditing()

        let written = await waitUntil("the ended edit did not reach history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [self.edited]
        }
        XCTAssertTrue(written)
        let entries = HistoryStore.loadEntries(from: historyURL)
        XCTAssertEqual(entries.map(\.text), [edited])
        XCTAssertEqual(entries.first?.addedAt, addedAt, "the edit rewrote the entry's date")
    }

    /// A keystroke queues no write; the batch is written after a quiet second.
    func testAQuietSecondWritesTheEditAndKeystrokesDoNot() async {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        let latest = edited + " Thanks."
        let started = ContinuousClock.now
        type(rig, target, edited)
        type(rig, target, latest)

        await HistoryStore.drain()
        XCTAssertEqual(
            HistoryStore.loadEntries(from: historyURL).map(\.text),
            [original],
            "a keystroke wrote the history file"
        )
        let written = await waitUntil("the quiet batch never reached history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [latest]
        }
        XCTAssertTrue(written)
        let elapsed = started.duration(to: .now)
        XCTAssertGreaterThanOrEqual(
            elapsed,
            .milliseconds(900),
            "the edit was written before the quiet delay ran out"
        )
    }

    /// A rewrite asked for after an original edit is kept on the edited entry.
    func testARewriteAfterAnOriginalEditIsStoredOnTheEditedEntry() async {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)
        rig.hud.actions.rewrite?(RewriteStyle.concise)

        let written = await waitUntil("the rewrite did not land on the edited entry") {
            let entries = HistoryStore.loadEntries(from: self.historyURL)
            return entries.count == 1
                && entries.first?.text == self.edited
                && entries.first?.rewrite?.versions.map(\.text) == [self.rewritten]
        }
        XCTAssertTrue(written, "the rewrite was dropped from the edited entry")
    }

    /// A version edit made after an original edit is kept on the edited entry.
    func testAVersionEditAfterAnOriginalEditIsStoredOnTheEditedEntry() async {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)
        rig.hud.actions.rewrite?(RewriteStyle.concise)
        let runner = rig.delegate.rewriteRunner
        let generated = await waitUntil("the rewrite did not complete") {
            runner.card?.versions.contains { !$0.isOriginal } == true
                && runner.card?.selectedVersionID == 1
        }
        XCTAssertTrue(generated)
        let versionTarget = InlineEditTarget.version(take: runner.currentTake, id: 1)
        XCTAssertTrue(
            rig.hud.actions.beginInlineEdit?(versionTarget) ?? false,
            "the version editor refused to begin"
        )
        rig.hud.actions.updateTranscript?(versionTarget, versionEdited)
        rig.hud.endInlineEditing()

        let written = await waitUntil("the version edit did not land on the edited entry") {
            let entries = HistoryStore.loadEntries(from: self.historyURL)
            return entries.count == 1
                && entries.first?.text == self.edited
                && entries.first?.rewrite?.versions.first?.text == self.versionEdited
        }
        XCTAssertTrue(written, "the version edit was dropped from the edited entry")
    }

    /// An emptied field leaves the entry at its last non-empty words, and
    /// typing again updates that same entry.
    func testEmptyingTheFieldKeepsTheEntryAndTypingAgainUpdatesTheSameOne() async {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [edited])

        type(rig, target, "")
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [edited], "an emptied field changed the entry")
        XCTAssertNil(rig.delegate.lastTranscriptForTesting)
        type(rig, target, "   \n")
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [edited], "blank words changed the entry")

        let again = "Send Priya the report by 17:00."
        type(rig, target, again)
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [again], "typing again changed another entry")
        XCTAssertEqual(rig.delegate.historyTextsForTesting.count, 1)
        rig.hud.endInlineEditing()

        let written = await waitUntil("the resumed edit did not reach history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [again]
        }
        XCTAssertTrue(written)
        let entries = HistoryStore.loadEntries(from: historyURL)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.addedAt, addedAt)
    }

    /// An edit that happens to match another entry deletes and merges nothing.
    func testAnEditEqualToAnotherEntryDeletesNothing() async {
        let other = "Call Priya at noon."
        let newer = addedAt.addingTimeInterval(60)
        let rig = makeRig(history: [
            HistoryStore.Entry(text: other, addedAt: newer),
            HistoryStore.Entry(text: original, addedAt: addedAt),
        ])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, other)

        XCTAssertEqual(
            rig.delegate.historyTextsForTesting,
            [other, other],
            "an edit matching another entry merged or dropped one"
        )
        rig.hud.endInlineEditing()
        let written = await waitUntil("the edit did not reach history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [other, other]
        }
        XCTAssertTrue(written)
        let entries = HistoryStore.loadEntries(from: historyURL)
        XCTAssertEqual(entries.count, 2, "an entry was deleted")
        XCTAssertEqual(entries.map(\.addedAt), [newer, addedAt], "an entry lost its place or date")
    }

    /// A take whose card carries no rewrite still reaches history.
    func testAnOriginalEditReachesHistoryWithoutARewriteCard() async {
        let rig = makeRig(
            history: [HistoryStore.Entry(text: original, addedAt: addedAt)],
            rewriteEnabled: false
        )
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        XCTAssertNil(rig.delegate.rewriteRunner.card, "the card offered a rewrite with the chips off")
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)

        XCTAssertEqual(rig.delegate.historyTextsForTesting, [edited])
        rig.hud.endInlineEditing()
        let written = await waitUntil("the edit of a take with no rewrite card did not reach history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [self.edited]
        }
        XCTAssertTrue(written)
    }

    /// A quit writes the edit that was still waiting for its quiet second.
    func testQuitWritesAPendingOriginalEdit() async {
        _ = NSApplication.shared
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)
        await HistoryStore.drain()
        XCTAssertEqual(
            HistoryStore.loadEntries(from: historyURL).map(\.text),
            [original],
            "the edit was on disk before the quiet delay ran out"
        )

        let reply = rig.delegate.applicationShouldTerminate(NSApplication.shared)
        XCTAssertEqual(reply, .terminateLater)
        await HistoryStore.drain()
        let written = await waitUntil("the quit did not write the pending edit") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [self.edited]
        }
        XCTAssertTrue(written)
    }

    /// The style chip's action asks the service with the words the person
    /// edited, not the ones the take arrived with.
    func testTheCardsRewriteRequestAfterAnOriginalEditUsesTheEditedWords() async {
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, edited)
        rig.hud.actions.rewrite?(RewriteStyle.concise)

        let asked = await waitUntil("the rewrite request never reached the service") {
            rig.stream.callCount == 1
        }
        XCTAssertTrue(asked)
        XCTAssertEqual(
            rig.stream.lastMessages?.last?.text,
            "<transcript>\n" + edited + "\n</transcript>",
            "the request used the old words"
        )
    }
}
