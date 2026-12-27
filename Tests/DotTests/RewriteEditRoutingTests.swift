import AppKit
import DotCore
import Foundation
import SwiftUI
import XCTest

@testable import Dot

/// Counts the Command-V a card paste asks for and answers with a value the
/// test sets, so no test ever posts a real key event.
@MainActor
private final class PasteCommandSpy {
    var answer = Paste.Outcome.sent
    private(set) var calls = 0

    func send() async -> Paste.Outcome {
        calls += 1
        return answer
    }
}

/// A blank field must never be what history stores, and a callback from one
/// editor must not land in another. The delegate is built
/// with an offscreen HUD and its real action wiring; no take is recorded and
/// no window is ordered on screen.
@MainActor
final class RewriteEditRoutingTests: XCTestCase {
    // XCTest makes an instance per test, so each test has a history of its own.
    private let historyDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("RewriteEditRoutingTests-\(UUID().uuidString)", isDirectory: true)

    override func tearDown() {
        try? FileManager.default.removeItem(at: historyDirectory)
        super.tearDown()
    }

    private let original = "Send the report to Priya by 5 pm."
    private let concise = "Send Priya the report by 5 pm."
    private let edited = "Send Priya the report by 17:00."

    private func makeRunner(
        delay: TimeInterval = 0.05,
        copy: @escaping (String) -> Void = { _ in },
        onFlush: ((RewriteCard, RewriteVersion) -> Void)? = nil
    ) -> RewriteRunner {
        let fields = FakeTextFieldAccess(document: original)
        let stream = RewriteStreamSpy(deltas: ["kept"])
        let factory = RewriteFactorySpy(provider: stream)
        let runner = RewriteRunner(
            factory: factory,
            textFields: fields,
            copy: copy,
            clipboardChanges: { 0 },
            sendPasteCommand: { _ in .failed },
            frontmost: { 42 },
            versionEditFlushDelay: delay
        )
        runner.onVersionEditFlush = onFlush
        return runner
    }

    private func seed(_ runner: RewriteRunner) {
        let saved = RewriteSnapshot(
            versions: [
                RewriteVersion(id: 1, origin: .style("concise"), title: "Concise", text: concise)
            ],
            selectedVersionID: 1
        )
        XCTAssertTrue(runner.restore(
            original: original,
            saved: saved,
            configuration: .default
        ))
    }

    private func wait(_ predicate: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    private func hostedDelegate() -> (AppDelegate, HUD) {
        let hud = HUD(offscreen: true)
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: historyDirectory.appendingPathComponent("history.json")
        )
        delegate.installHUDActions()
        hud.showTranscript(text: original, delivery: .pasted, elapsed: "0:05")
        let saved = RewriteSnapshot(
            versions: [
                RewriteVersion(id: 1, origin: .style("concise"), title: "Concise", text: concise)
            ],
            selectedVersionID: 1
        )
        XCTAssertTrue(delegate.rewriteRunner.restore(
            original: original,
            saved: saved,
            configuration: .default
        ))
        return (delegate, hud)
    }

    func testABlankFlushKeepsTheLastNonBlankWordsInHistory() async {
        var runner: RewriteRunner!
        var persisted: [RewriteSnapshot?] = []
        runner = makeRunner(onFlush: { card, _ in persisted.append(RewriteSnapshot(card: card)) })
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))
        XCTAssertTrue(runner.editVersion("   "))

        let fired = await wait { !persisted.isEmpty }
        XCTAssertTrue(fired, "the quiet flush did not run")
        XCTAssertEqual(persisted.first??.versions.map(\.text), [edited])
        XCTAssertEqual(persisted.first??.selectedVersionID, 1)
        XCTAssertEqual(runner.card?.selectedVersion.text, "   ", "the live field was changed by a flush")
    }

    func testAResetWhileBlankKeepsTheLastNonBlankWordsInHistory() {
        var persisted: [RewriteSnapshot?] = []
        let runner = makeRunner(onFlush: { card, _ in persisted.append(RewriteSnapshot(card: card)) })
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))
        XCTAssertTrue(runner.editVersion("  "))
        runner.reset()

        XCTAssertEqual(persisted.first??.versions.map(\.text), [edited])
        XCTAssertEqual(persisted.first??.selectedVersionID, 1)
    }

    func testALateVersionUpdateAfterSelectingOriginalChangesNothing() {
        let (delegate, hud) = hostedDelegate()
        let runner = delegate.rewriteRunner
        _ = hud.actions.beginInlineEdit?(.version(take: runner.currentTake, id: 1))
        var moved = runner.card
        moved?.select(versionID: 0)
        hud.setRewrite(moved)
        hud.actions.updateTranscript?(.version(take: runner.currentTake, id: 1), "stale version words")

        XCTAssertEqual(runner.card?.original, original, "a stale version edit rebased the original")
        XCTAssertEqual(
            runner.card?.versions.first(where: { $0.id == 1 })?.text,
            concise,
            "a version update after the selection moved still landed"
        )
    }

    func testAnOriginalUpdateWhileEditingAVersionChangesNothing() {
        let (delegate, hud) = hostedDelegate()
        let runner = delegate.rewriteRunner
        _ = hud.actions.beginInlineEdit?(.version(take: runner.currentTake, id: 1))
        hud.actions.updateTranscript?(.original(transcript: hud.transcriptIdentity), "words from the original")

        XCTAssertEqual(
            runner.card?.versions.first(where: { $0.id == 1 })?.text,
            concise,
            "an Original update was written into the version being edited"
        )
        XCTAssertEqual(runner.card?.original, original)
    }

    func testAnUpdateFromAPreviousTakeIsDropped() {
        let (delegate, hud) = hostedDelegate()
        let runner = delegate.rewriteRunner
        _ = hud.actions.beginInlineEdit?(.version(take: runner.currentTake, id: 1))
        let previousTake = runner.currentTake
        runner.reset()
        seed(runner)
        hud.actions.updateTranscript?(.version(take: previousTake, id: 1), "late keystroke")

        XCTAssertEqual(runner.card?.versions.first(where: { $0.id == 1 })?.text, concise)
        XCTAssertEqual(runner.card?.original, original)
    }

    func testCopyNamingAnotherVersionWritesNothing() {
        var copied: [String] = []
        let runner = makeRunner(copy: { copied.append($0) })
        seed(runner)
        XCTAssertFalse(runner.copySelected(versionID: 2, take: runner.currentTake))
        XCTAssertTrue(copied.isEmpty, "Copy named a version the card was not showing")
        XCTAssertTrue(runner.copySelected(versionID: 1, take: runner.currentTake))
        XCTAssertEqual(copied, [concise])
    }

    private func hudDisplayedText(_ model: HUDModel) -> String? {
        if case .transcript(let text, _, _, _) = model.mode { return text }
        return nil
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        var found: [NSTextView] = []
        if let text = view as? NSTextView { found.append(text) }
        for subview in view.subviews {
            found.append(contentsOf: textViews(in: subview))
        }
        return found
    }

    func testASecondBeginWhileBlankKeepsTheFallback() {
        var copied: [String] = []
        var persisted: [RewriteSnapshot?] = []
        let runner = makeRunner(
            copy: { copied.append($0) },
            onFlush: { card, _ in persisted.append(RewriteSnapshot(card: card)) }
        )
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))
        XCTAssertTrue(runner.editVersion("   "))
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion("  "))

        XCTAssertTrue(runner.copySelected(versionID: 1, take: runner.currentTake))
        XCTAssertEqual(copied, [edited], "Copy delivered blank after a second begin")
        XCTAssertEqual(persisted.first??.versions.map(\.text), [edited])
    }

    func testARejectedOriginalUpdateLeavesTheModelAlone() throws {
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.cardSize = HUD.transcriptSize(text: original)
        model.mode = .transcript(text: original, delivery: .pasted, elapsed: "0:05")
        var actions = HUDActions()
        actions.updateTranscript = { _, _ in }
        actions.copy = {}
        actions.paste = {}
        actions.settings = {}
        actions.close = {}
        let size = model.cardSize
        let window = OffscreenWindow(size: size)
        defer { window.orderOut(nil) }
        let root = AnyView(
            HUDView(model: model, showsShadow: false, animated: false, actions: actions)
                .frame(width: size.width, height: size.height)
        )
        let host = HUDHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()

        let textView = try XCTUnwrap(textViews(in: host).first)
        textView.insertText("rejected", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(hudDisplayedText(model), original, "a rejected Original edit changed the displayed transcript")
    }

    func testARejectedVersionBeginLeavesTheHUDIdle() {
        let (delegate, hud) = hostedDelegate()
        _ = hud.actions.beginInlineEdit?(.version(take: delegate.rewriteRunner.currentTake, id: 99))
        XCTAssertNil(hud.inlineEditTarget, "a rejected begin still installed an edit session")
        XCTAssertFalse(hud.isEditingRewriteVersion)
        XCTAssertFalse(hud.isEditingOriginalTranscript)
        XCTAssertFalse(hud.isKeyForInlineEdit)
    }

    func testReplacingTheTranscriptClearsTheEditSession() {
        let (delegate, hud) = hostedDelegate()
        XCTAssertNotNil(delegate)
        hud.actions.selectOriginal?()
        let identity = hud.transcriptIdentity
        _ = hud.actions.beginInlineEdit?(.original(transcript: identity))
        hud.showTranscript(text: "A different take.", delivery: .copied, elapsed: "0:01")
        hud.actions.updateTranscript?(.original(transcript: identity), "late words")
        XCTAssertEqual(hud.displayedTranscript, "A different take.")
    }

    func testAnOriginalUpdateFromAPreviousTakeIsDropped() {
        let (delegate, hud) = hostedDelegate()
        XCTAssertNotNil(delegate)
        hud.actions.selectOriginal?()
        let identity = hud.transcriptIdentity
        _ = hud.actions.beginInlineEdit?(.original(transcript: identity))
        hud.showTranscript(text: "A newer take.", delivery: .pasted, elapsed: "0:02")
        hud.actions.updateTranscript?(.original(transcript: identity), "late original words")
        XCTAssertEqual(hud.displayedTranscript, "A newer take.")
    }

    private func hostedTranscript() -> (HUDModel, HUDHostingView, OffscreenWindow) {
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.cardSize = HUD.transcriptSize(text: original)
        model.mode = .transcript(text: original, delivery: .pasted, elapsed: "0:05")
        let size = model.cardSize
        let window = OffscreenWindow(size: size)
        window.ignoresMouseEvents = true
        var actions = HUDActions()
        actions.beginInlineEdit = { _ in false }
        actions.canEditInline = { _ in false }
        actions.endInlineEdit = { _ in }
        actions.updateTranscript = { _, _ in }
        actions.copy = {}
        actions.paste = {}
        actions.settings = {}
        actions.close = {}
        let root = AnyView(
            HUDView(model: model, showsShadow: false, animated: false, actions: actions)
                .frame(width: size.width, height: size.height)
        )
        let host = HUDHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        return (model, host, window)
    }

    func testARejectedNativeEditLeavesTheFieldAlone() throws {
        let (model, host, window) = hostedTranscript()
        defer { window.orderOut(nil) }
        let textView = try XCTUnwrap(textViews(in: host).first)
        textView.insertText("rejected", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(textView.string, original, "the native field showed words the app rejected")
        XCTAssertEqual(hudDisplayedText(model), original)
    }

    func testARejectedBeginDoesNotFocusTheField() {
        let (window, field, other) = hostedFields()
        var began = false
        field.onMouseDownStartEditing = { began = true; return false }
        XCTAssertFalse(field.beginEditingIfAllowed())
        XCTAssertTrue(began, "the begin callback was not reached")
        XCTAssertFalse(field.isEditable, "a rejected begin left the field writable")
        XCTAssertTrue(window.firstResponder === other, "a rejected begin moved the focus")
        window.close()
    }

    func testAnAcceptedBeginFocusesTheField() {
        let (window, field, _) = hostedFields()
        field.onMouseDownStartEditing = { true }
        XCTAssertTrue(field.beginEditingIfAllowed())
        XCTAssertTrue(field.isEditable)
        XCTAssertTrue(window.firstResponder === field, "an accepted begin did not take the focus")
        window.close()
    }

    private func hostedFields() -> (NSWindow, HUDTranscriptNSTextView, NSTextView) {
        let window = OffscreenWindow(size: CGSize(width: 400, height: 100), styleMask: [.borderless])
        let field = HUDTranscriptNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        let other = NSTextView(frame: NSRect(x: 200, y: 0, width: 200, height: 80))
        window.contentView?.addSubview(field)
        window.contentView?.addSubview(other)
        XCTAssertTrue(window.makeFirstResponder(other))
        return (window, field, other)
    }

    func testAPressEndedBeforeRecordingKeepsTheVersionEdit() {
        let (delegate, hud) = hostedDelegate()
        let runner = delegate.rewriteRunner
        let take = runner.currentTake
        _ = hud.actions.beginInlineEdit?(.version(take: take, id: 1))
        delegate.beginRecordingAfterMousePressEnded()
        hud.actions.updateTranscript?(.version(take: take, id: 1), "typed after press")

        XCTAssertNotNil(runner.card, "a press that never recorded cleared the rewrite card")
        XCTAssertEqual(runner.currentTake, take, "a press that never recorded started a new take")
        XCTAssertEqual(runner.card?.selectedVersion.text, "typed after press")
    }

    /// The Command-V a card Paste sends refuses under XCTest, so a hosted
    /// delegate can never post a real keystroke to the machine running the
    /// tests. The key event itself is a spy, so the guard is proven without
    /// any chance of reaching the real one.
    func testTheCardPasteCommandRefusesUnderXCTest() async {
        let spy = PasteCommandSpy()
        let access = Paste.Access(trusted: true, postAccess: true)

        let underTest = await AppDelegate.cardPasteCommand(
            access: access,
            underXCTest: { true },
            paste: { _ in await spy.send() }
        )
        XCTAssertEqual(underTest, .failed, "the card's paste command posted a real Command-V under XCTest")
        XCTAssertEqual(spy.calls, 0, "the key event was asked for under XCTest")

        XCTAssertTrue(SingleInstance.runsUnderXCTest(), "the test process is not recognised as XCTest")

        spy.answer = .sent
        let sent = await AppDelegate.cardPasteCommand(
            access: access,
            underXCTest: { false },
            paste: { _ in await spy.send() }
        )
        XCTAssertEqual(sent, .sent)
        XCTAssertEqual(spy.calls, 1)

        spy.answer = .notPermitted
        let refused = await AppDelegate.cardPasteCommand(
            access: access,
            underXCTest: { false },
            paste: { _ in await spy.send() }
        )
        XCTAssertEqual(refused, .notPermitted)
        XCTAssertEqual(spy.calls, 2)
    }

    /// The delegate's card Paste command refuses under XCTest, so the version
    /// goes on the clipboard and no keystroke is posted.
    func testACardPasteThroughTheDelegateFallsBackWhenTheCommandIsRefused() async {
        let hud = HUD(offscreen: true)
        let fields = FakeTextFieldAccess(document: original)
        fields.hasFocusedField = false
        var copied: [String] = []
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: historyDirectory.appendingPathComponent("history.json"),
            textFields: fields,
            copyToClipboard: { copied.append($0) }
        )
        delegate.pasteSystem.clipboardChanges = { 0 }
        delegate.installHUDActions()
        hud.showTranscript(text: original, delivery: .pasted, elapsed: "0:05")
        let saved = RewriteSnapshot(
            versions: [
                RewriteVersion(id: 1, origin: .style("concise"), title: "Concise", text: concise)
            ],
            selectedVersionID: 1
        )
        XCTAssertTrue(delegate.rewriteRunner.restore(
            original: original,
            saved: saved,
            configuration: .default
        ))
        let runner = delegate.rewriteRunner

        let outcome = await runner.pasteSelectedOutcome(versionID: 1, take: runner.currentTake)

        XCTAssertEqual(
            outcome,
            .fallbackCopied,
            "a paste whose command XCTest refuses did not fall back to the clipboard"
        )
        XCTAssertEqual(copied, [concise])
        XCTAssertEqual(runner.card?.note, RewriteCard.pasteFailedNote)
    }

}
