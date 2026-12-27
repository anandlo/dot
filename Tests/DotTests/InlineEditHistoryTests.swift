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

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            AppDelegate.historyOffscreenForTesting = false
        }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let stream: RewriteStreamSpy
        let clipboard: ClipboardBox
    }

    /// What the injected clipboard received, safe to read from any thread.
    private final class ClipboardBox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []

        func record(_ text: String) {
            lock.lock()
            values.append(text)
            lock.unlock()
        }

        var copied: [String] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    /// A one-value box a test can flip while a task reads it.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            set {
                lock.lock()
                value = newValue
                lock.unlock()
            }
        }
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
            sendPasteCommand: { _ in .failed },
            frontmost: { 42 },
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 0.2)
        )
        var config = DotConfig.default
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        config.assistant.rewrite.enabled = rewriteEnabled
        config.historyLimit = 100
        let hud = HUD(offscreen: true)
        let clipboard = ClipboardBox()
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: historyURL,
            readsStoredConfiguration: false,
            configuration: config,
            textFields: FakeTextFieldAccess(document: original),
            copyToClipboard: { clipboard.record($0) }
        )
        delegate.suppressMenuRefreshForTesting(true)
        delegate.setRewriteRunnerForTesting(runner)
        delegate.installHUDActions()
        return Rig(delegate: delegate, hud: hud, stream: stream, clipboard: clipboard)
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
        XCTAssertEqual(
            rig.clipboard.copied,
            [edited],
            "the edit wrote to the real pasteboard instead of the injected clipboard"
        )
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
    ///
    /// The keystroke half runs with the delay set to thirty seconds, so a stall
    /// on the main actor cannot turn the check into a race with the timer.
    func testAQuietSecondWritesTheEditAndKeystrokesDoNot() async {
        let silent = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        silent.delegate.historyEditFlushDelay = 30
        silent.delegate.showRememberedTranscript(original, delivery: .copied)
        let silentTarget = beginOriginalEdit(silent)
        type(silent, silentTarget, edited)
        type(silent, silentTarget, edited + " Thanks.")

        await HistoryStore.drain()
        XCTAssertEqual(
            HistoryStore.loadEntries(from: historyURL).map(\.text),
            [original],
            "a keystroke wrote the history file"
        )
        silent.hud.endInlineEditing()
        await HistoryStore.drain()

        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        let latest = edited + " Thanks."
        let started = ContinuousClock.now
        type(rig, target, latest)
        let written = await waitUntil("the quiet batch never reached history.json", timeout: 5) {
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
        rig.delegate.historyEditFlushDelay = 30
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

    private let collided = "Call Priya at noon."

    private var savedSnapshot: RewriteSnapshot {
        RewriteSnapshot(
            versions: [
                RewriteVersion(
                    id: 1,
                    origin: .style("concise"),
                    title: "Concise",
                    text: "Call Priya at noon, please."
                )
            ],
            selectedVersionID: 1
        )
    }

    /// A take whose edit makes its words match a newer entry keeps its own
    /// place: neither entry takes the other's words, date or versions.
    func testACollidingEditKeepsEachEntryInItsOwnPlace() async {
        let newer = addedAt.addingTimeInterval(60)
        let saved = savedSnapshot
        let rig = makeRig(history: [
            HistoryStore.Entry(text: collided, addedAt: newer, rewrite: saved),
            HistoryStore.Entry(text: original, addedAt: addedAt),
        ])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, collided)
        type(rig, target, collided + "!")
        rig.hud.endInlineEditing()

        let entries = rig.delegate.historyEntriesForTesting
        XCTAssertEqual(entries.map(\.text), [collided, collided + "!"])
        XCTAssertEqual(entries[0].addedAt, newer, "the newer entry's date moved")
        XCTAssertEqual(entries[0].rewrite, saved, "the newer entry lost or changed its versions")
        XCTAssertEqual(entries[1].addedAt, addedAt, "the edited entry's date moved")
        XCTAssertNil(entries[1].rewrite, "the edited entry kept versions built on the old words")

        let written = await waitUntil("the colliding edit did not reach history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [self.collided, self.collided + "!"]
        }
        XCTAssertTrue(written)
        let stored = HistoryStore.loadEntries(from: historyURL)
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored[0].addedAt, newer)
        XCTAssertEqual(stored[0].rewrite, saved)
        XCTAssertEqual(stored[1].addedAt, addedAt)
        XCTAssertNil(stored[1].rewrite)
    }

    /// A rewrite of a take whose words collide with a newer entry stays on the
    /// take's own entry and leaves the newer entry's versions alone.
    func testARewriteAfterACollidingEditStaysOnTheTakesOwnEntry() async {
        let newer = addedAt.addingTimeInterval(60)
        let saved = savedSnapshot
        let rig = makeRig(history: [
            HistoryStore.Entry(text: collided, addedAt: newer, rewrite: saved),
            HistoryStore.Entry(text: original, addedAt: addedAt),
        ])
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        type(rig, target, collided)
        rig.hud.actions.rewrite?(RewriteStyle.concise)

        let written = await waitUntil("the rewrite was filed on the newer entry or dropped") {
            let entries = HistoryStore.loadEntries(from: self.historyURL)
            return entries.count == 2
                && entries[0].text == self.collided
                && entries[0].rewrite == saved
                && entries[1].text == self.collided
                && entries[1].rewrite?.versions.map(\.text) == [self.rewritten]
        }
        XCTAssertTrue(written)
        let entries = rig.delegate.historyEntriesForTesting
        XCTAssertEqual(entries[0].rewrite, saved, "the newer entry's versions changed")
        XCTAssertEqual(entries[1].rewrite?.versions.map(\.text), [rewritten])
    }

    /// A take delivered through the delegate itself is tracked like a
    /// remembered one: an inline edit replaces its entry at once and on disk.
    func testATakeDeliveredThroughTheDelegateSavesItsEdit() async {
        let rig = makeRig(history: [])
        rig.delegate.debugHandleTranscriptForTesting(original)
        let shown = await waitUntil("the delivered take did not reach the card") {
            rig.hud.displayedTranscript == self.original
        }
        XCTAssertTrue(shown)
        XCTAssertEqual(
            rig.clipboard.copied,
            [original],
            "the delivery wrote to the real pasteboard instead of the injected clipboard"
        )
        let target = InlineEditTarget.original(transcript: rig.hud.transcriptIdentity)
        XCTAssertTrue(
            rig.hud.actions.beginInlineEdit?(target) ?? false,
            "the card refused to begin inline editing"
        )
        rig.hud.actions.updateTranscript?(target, edited)
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [edited])
        rig.hud.endInlineEditing()

        let written = await waitUntil("the delivered take's edit did not reach history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [self.edited]
        }
        XCTAssertTrue(written)
    }

    /// An open History window redraws with the edited words when the quiet
    /// flush lands, without being brought forward or taking the edit's key.
    func testAnOpenHistoryWindowShowsTheEditedWords() async {
        _ = NSApplication.shared
        AppDelegate.historyOffscreenForTesting = true
        defer {
            NSApplication.shared.windows.first { $0.title == "History" }?.close()
        }
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.historyEditFlushDelay = 0.05
        let windowsBefore = Set(NSApplication.shared.windows.map { ObjectIdentifier($0) })
        rig.hud.actions.history?()
        let opened = await waitUntil("the History window did not open with the history") {
            rig.delegate.historyShownForTesting == [self.original]
        }
        XCTAssertTrue(opened)
        let historyWindow = NSApplication.shared.windows.first {
            $0.title == "History" && $0.isVisible
                && !windowsBefore.contains(ObjectIdentifier($0))
        }
        XCTAssertNotNil(historyWindow, "the History window is not on screen")

        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        let reveals = DotWindowHost.debugRevealCount
        type(rig, target, edited)

        let refreshed = await waitUntil("the open History window did not show the edited words") {
            rig.delegate.historyShownForTesting == [self.edited]
        }
        XCTAssertTrue(refreshed, "the open History window kept the dictated words")
        XCTAssertEqual(
            DotWindowHost.debugRevealCount,
            reveals,
            "the refresh brought the History window forward"
        )
        XCTAssertTrue(rig.hud.isEditingOriginalTranscript, "the refresh ended the edit on the card")
        XCTAssertEqual(rig.hud.inlineEditTarget, target)
    }

    /// A lower history limit that trims the take's entry stops tracking it:
    /// an edit changes nothing that remains, and an open History window shows
    /// the trimmed list.
    func testALoweredHistoryLimitDropsTheTakeAndRedrawsTheWindow() async {
        _ = NSApplication.shared
        AppDelegate.historyOffscreenForTesting = true
        defer {
            NSApplication.shared.windows.first { $0.title == "History" }?.close()
        }
        let survivor = "Call Priya at noon."
        let rig = makeRig(history: [
            HistoryStore.Entry(text: survivor, addedAt: addedAt.addingTimeInterval(120)),
            HistoryStore.Entry(text: "Send the report.", addedAt: addedAt.addingTimeInterval(60)),
            HistoryStore.Entry(text: original, addedAt: addedAt),
        ])
        rig.hud.actions.history?()
        let opened = await waitUntil("the History window did not open with the history") {
            rig.delegate.historyShownForTesting.count == 3
        }
        XCTAssertTrue(opened)
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)

        rig.delegate.updateConfigurationForTesting { $0.historyLimit = 1 }
        rig.delegate.debugApplyHistoryLimitForTesting()
        let trimmed = await waitUntil("the History window did not show the trimmed list") {
            rig.delegate.historyShownForTesting == [survivor]
        }
        XCTAssertTrue(trimmed, "the open History window kept the dropped entries")
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [survivor])

        type(rig, target, edited)
        XCTAssertEqual(rig.delegate.historyTextsForTesting, [survivor], "the edit landed on a surviving entry")
        let entries = rig.delegate.historyEntriesForTesting
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.text, survivor)
        XCTAssertEqual(entries.first?.addedAt, addedAt.addingTimeInterval(120))
        await HistoryStore.drain()
        let stored = HistoryStore.loadEntries(from: historyURL)
        XCTAssertEqual(stored.map(\.text), [survivor])
        XCTAssertEqual(stored.first?.addedAt, addedAt.addingTimeInterval(120))
    }

    /// A redraw that lands while a mouse button is held waits for the click to
    /// finish before it replaces the History window's content.
    func testAHistoryRefreshWaitsForAHeldMouseButton() async {
        _ = NSApplication.shared
        AppDelegate.historyOffscreenForTesting = true
        defer {
            NSApplication.shared.windows.first { $0.title == "History" }?.close()
        }
        let rig = makeRig(history: [HistoryStore.Entry(text: original, addedAt: addedAt)])
        rig.delegate.historyEditFlushDelay = 0.05
        rig.hud.actions.history?()
        let opened = await waitUntil("the History window did not open with the history") {
            rig.delegate.historyShownForTesting == [self.original]
        }
        XCTAssertTrue(opened)
        rig.delegate.showRememberedTranscript(original, delivery: .copied)
        let target = beginOriginalEdit(rig)
        let pressed = Flag()
        rig.delegate.mouseButtonPressed = { pressed.isSet }
        pressed.isSet = true
        type(rig, target, edited)

        let flushed = await waitUntil("the quiet flush never reached history.json") {
            HistoryStore.loadEntries(from: self.historyURL).map(\.text) == [self.edited]
        }
        XCTAssertTrue(flushed)
        XCTAssertEqual(
            rig.delegate.historyShownForTesting,
            [original],
            "the History window redrew under a held mouse button"
        )

        pressed.isSet = false
        let refreshed = await waitUntil(
            "the History window did not redraw after the press ended",
            timeout: 1
        ) {
            rig.delegate.historyShownForTesting == [self.edited]
        }
        XCTAssertTrue(refreshed)
    }
}
