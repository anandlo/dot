import AppKit
import DotCore
import Foundation
import XCTest

@testable import Dot

/// Edits to a finished version belong to that version and to the take it came
/// from. The fakes are memory only: no card is shown and no clipboard is
/// touched except through the runner's own explicit Copy.
@MainActor
final class RewriteRunnerEditTests: XCTestCase {
    private let original = "Send the report to Priya by 5 pm, and don't forget the appendix."
    private let concise = "Send Priya the report by 5 pm; don't forget the appendix."
    private let edited = "Send Priya the report by 17:00; don't forget the appendix."
    private let configuration = RewriteConfiguration.default

    private lazy var fields = FakeTextFieldAccess(document: original)
    private lazy var stream = RewriteStreamSpy(deltas: ["Send Priya the report by 17:00."])
    private lazy var factory = RewriteFactorySpy(provider: stream)
    private var copied: [String] = []
    private var pasteCommands = 0

    private func makeRunner(
        delay: TimeInterval = 1.0,
        onFlush: ((RewriteCard, RewriteVersion) -> Void)? = nil
    ) -> RewriteRunner {
        let runner = RewriteRunner(
            factory: factory,
            textFields: fields,
            copy: { [weak self] text in self?.copied.append(text) },
            clipboardChanges: { [weak self] in self?.copied.count ?? 0 },
            sendPasteCommand: { [weak self] _ in
                self?.pasteCommands += 1
                return .sent
            },
            askAccess: { Paste.Access(trusted: true, postAccess: true) },
            frontmost: { 42 },
            now: Date.init,
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 0.2),
            versionEditFlushDelay: delay
        )
        runner.onVersionEditFlush = onFlush
        return runner
    }

    private func seed(_ runner: RewriteRunner, text: String? = nil) {
        let saved = RewriteSnapshot(
            versions: [
                RewriteVersion(id: 1, origin: .style("concise"), title: "Concise", text: text ?? concise)
            ],
            selectedVersionID: 1
        )
        XCTAssertTrue(runner.restore(
            original: original,
            saved: saved,
            configuration: configuration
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

    func testEditingAVersionStaysOnThatTakeAndNeverCopies() {
        let runner = makeRunner()
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))
        XCTAssertEqual(runner.card?.selectedVersion.text, edited)
        XCTAssertEqual(runner.card?.original, original, "the transcript was rebased by a version edit")
        XCTAssertEqual(runner.card?.versions.count, 2, "other versions were cleared")
        XCTAssertEqual(runner.card?.versions[0].text, original)
        XCTAssertTrue(copied.isEmpty, "a version edit wrote to the clipboard")
        XCTAssertTrue(fields.writes.isEmpty, "a version edit pasted somewhere")
        runner.endVersionEdit()
    }

    func testCopyAndPasteDeliverTheEditedWords() async {
        let runner = makeRunner()
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))

        XCTAssertTrue(runner.copySelected(edited))
        XCTAssertEqual(copied, [edited])
        XCTAssertEqual(runner.card?.selectedVersion.text, edited)
        let copiedBeforePaste = copied.count
        let pasted = await runner.pasteSelected(edited)
        XCTAssertTrue(pasted)
        XCTAssertEqual(pasteCommands, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(copied.count, copiedBeforePaste + 1, "the paste did not copy the edited words")
        XCTAssertEqual(copied.last, edited, "the clipboard did not hold the edited words")
        XCTAssertEqual(fields.writes, [], "the paste wrote through Accessibility")
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
    }

    func testRerunAfterAnEditStillAsksAboutTheOriginal() async {
        let runner = makeRunner()
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))
        runner.endVersionEdit()

        runner.rerun(configuration: configuration)
        let asked = await wait { self.stream.callCount == 1 }
        XCTAssertTrue(asked)
        let prompt = stream.lastMessages?.last?.text ?? ""
        XCTAssertTrue(prompt.contains(original), "the rerun used the edited version")
        XCTAssertFalse(prompt.contains(edited), "the edited words reached the model")
    }

    func testABlankEditRevertsAndDeliveryUsesTheLastNonBlankWords() async {
        let runner = makeRunner()
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))
        XCTAssertTrue(runner.editVersion("   "))
        XCTAssertEqual(runner.card?.selectedVersion.text, "   ")

        XCTAssertTrue(runner.copySelected("   "))
        XCTAssertEqual(copied, [edited], "a blank field delivered blank words")
        XCTAssertEqual(runner.card?.selectedVersion.text, edited, "the blank edit was not reverted")

        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(" \n "))
        let copiedBeforePaste = copied.count
        let pasted = await runner.pasteSelected(" \n ")
        XCTAssertTrue(pasted)
        XCTAssertEqual(pasteCommands, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            copied.count,
            copiedBeforePaste + 1,
            "the paste did not copy the last non-blank words"
        )
        XCTAssertEqual(copied.last, edited, "the clipboard did not hold the last non-blank words")
        XCTAssertEqual(fields.writes, [], "the paste wrote through Accessibility")
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(runner.card?.selectedVersion.text, edited)
    }

    func testHistoryWritesAreCoalescedAndFlushWhenEditingEnds() async {
        XCTAssertEqual(RewriteRunner.versionEditFlushDelay, 1.0)
        var flushes: [RewriteVersion] = []
        let runner = makeRunner(delay: 0.05, onFlush: { _, version in flushes.append(version) })
        seed(runner)

        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion("one"))
        XCTAssertTrue(runner.editVersion("two"))
        XCTAssertTrue(runner.editVersion("three"))
        try? await Task.sleep(for: .milliseconds(10))
        XCTAssertTrue(flushes.isEmpty, "a keystroke wrote history on its own")
        runner.endVersionEdit()
        XCTAssertEqual(flushes.count, 1)
        XCTAssertEqual(flushes.first?.text, "three")
        XCTAssertEqual(flushes.first?.id, 1)

        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion("quiet batch"))
        let timerFired = await wait { flushes.count == 2 }
        XCTAssertTrue(timerFired, "the delay did not flush a quiet batch")
        XCTAssertEqual(flushes.last?.text, "quiet batch")
        runner.endVersionEdit()
        XCTAssertEqual(flushes.count, 2, "ending a written batch wrote it twice")
    }

    func testAnEditAgainstAReplacedTakeIsDropped() {
        let runner = makeRunner()
        seed(runner)
        runner.beginVersionEdit(versionID: 1)
        XCTAssertTrue(runner.editVersion(edited))

        runner.reset()
        XCTAssertTrue(runner.begin(
            text: "A different take.",
            delivery: .copied,
            destination: nil,
            configuration: configuration,
            anchor: nil
        ))
        XCTAssertFalse(runner.editVersion("late keystroke"))
        XCTAssertEqual(runner.card?.original, "A different take.")
        XCTAssertEqual(runner.card?.versions.map(\.text), ["A different take."])
    }
}
