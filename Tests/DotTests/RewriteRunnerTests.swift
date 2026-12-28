import AppKit
import DotCore
import Foundation
import XCTest

@testable import Dot

/// Versions, not one rewrite.
///
/// The provider and the Accessibility API are both faked: the runner's job is
/// the order of the calls, the versions it keeps and the states it reports, and
/// none of that needs a socket or another application's window.
@MainActor
final class RewriteRunnerTests: XCTestCase {
    private let original = "Send the report to Priya by 5 pm, and don't forget the appendix."
    private let rewritten = "Send Priya the report by 5 pm; don't forget the appendix."
    private let formal = "Please send the report to Priya by 5 pm; do not forget the appendix."
    private let configuration = RewriteConfiguration.default

    private lazy var clock = MutableDate()
    private lazy var fields = FakeTextFieldAccess(document: original)
    private lazy var stream = RewriteStreamSpy(deltas: chunks(of: rewritten))
    private lazy var factory = RewriteFactorySpy(provider: stream)
    private lazy var copied: [String] = []
    private lazy var cards: [RewriteCard] = []
    private lazy var sender = FakePasteSender()
    private lazy var runner = makeRunner()

    private func makeRunner(
        factory: (any RewriteProviderFactory)? = nil,
        fields: FakeTextFieldAccess? = nil,
        frontmost: @escaping () -> Int32? = { 42 },
        timing: RewriteRunner.Timing = RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 0.2),
        ownProcessIdentifier: Int32 = 1_000_000,
        ownBundleIdentifier: String = "com.example.dot",
        applicationName: @escaping (Int32) -> String? = { _ in "Mail" },
        sender: FakePasteSender? = nil,
        accessibilityGranted: @escaping () -> Bool = { true },
        bundleIdentifier: @escaping (Int32) -> String? = { _ in "com.example.frontmost" }
    ) -> RewriteRunner {
        let pasteSender = sender ?? self.sender
        pasteSender.clipboard = { [weak self] in self?.copied.last }
        let runner = RewriteRunner(
            factory: factory ?? self.factory,
            textFields: fields ?? self.fields,
            copy: { [weak self] text in self?.copied.append(text) },
            clipboardChanges: { [weak self] in self?.copied.count ?? 0 },
            sendPasteCommand: { _ in await pasteSender.send() },
            askAccess: {
                Paste.Access(trusted: accessibilityGranted(), postAccess: accessibilityGranted())
            },
            bundleIdentifier: bundleIdentifier,
            frontmost: frontmost,
            now: { [weak self] in self?.clock.value ?? Date() },
            timing: timing,
            ownProcessIdentifier: ownProcessIdentifier,
            ownBundleIdentifier: ownBundleIdentifier,
            applicationName: applicationName
        )
        runner.onChange = { [weak self] card in
            if let card { self?.cards.append(card) }
        }
        return runner
    }

    private func chunks(of text: String, size: Int = 4) -> [String] {
        stride(from: 0, to: text.count, by: size).map { offset in
            let start = text.index(text.startIndex, offsetBy: offset)
            let end = text.index(start, offsetBy: min(size, text.count - offset))
            return String(text[start ..< end])
        }
    }

    private func begin(
        runner: RewriteRunner? = nil,
        text: String? = nil,
        anchor: Bool = true,
        delivery: HUDDelivery = .pasted,
        at takenAt: Date? = nil
    ) -> Bool {
        let target = runner ?? self.runner
        let source = text ?? original
        let captured = anchor
            ? target.captureAnchor(insertedText: source, at: clock.value)
            : nil
        return target.begin(
            text: source,
            delivery: delivery,
            destination: "Mail",
            configuration: configuration,
            anchor: captured,
            at: takenAt
        )
    }

    private func generated(_ runner: RewriteRunner? = nil) -> Bool {
        (runner ?? self.runner).card.map { card in
            card.versions.contains { !$0.isOriginal }
        } ?? false
    }

    /// Waits for the runner's main-actor task, yielding the actor so it runs.
    private func wait(
        _ predicate: @escaping () -> Bool,
        seconds: TimeInterval = 3
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    /// Asserts that a condition becomes true after the runner's task runs.
    private func expectTrue(
        _ predicate: @escaping () -> Bool,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let held = await wait(predicate)
        XCTAssertTrue(held, message, file: file, line: line)
    }

    // MARK: - The day a rewrite is filed under

    /// A sentence said again on another day has its rewrite filed under the day
    /// it was said again.
    ///
    /// The history keeps the first date it saw for a sentence, so a lookup there
    /// would file the second day's rewrite under the first day, and the first
    /// day's file would change under a person reading it.
    func testARewriteIsFiledUnderTheDeliveryThatProducedIt() async throws {
        let dayOne = utc(2026, 11, 16, 9, 0)
        let dayFive = utc(2026, 11, 20, 9, 0)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-delivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let calendar = fixedUTC()
        let archive = TranscriptArchive(calendar: { calendar }, now: { Date() })
        let dayOneFile = folder.appendingPathComponent("2026-11-16.md")

        try await archive.recordTake("Sounds good.", at: dayOne, folder: folder)
        let firstDay = try Data(contentsOf: dayOneFile)

        XCTAssertTrue(begin(text: "Sounds good.", at: dayFive))
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }

        let record = try XCTUnwrap(runner.card?.archiveRecord)
        XCTAssertEqual(record.takenAt, dayFive, "the card did not carry this delivery's instant")
        try await archive.recordTake(record.text, at: record.takenAt, folder: folder)
        try await archive.recordVersions(
            of: record.text,
            takenAt: record.takenAt,
            versions: record.versions,
            folder: folder
        )

        let fifthDay = try String(
            contentsOf: folder.appendingPathComponent("2026-11-20.md"),
            encoding: .utf8
        )
        XCTAssertTrue(fifthDay.contains("### Concise"), fifthDay)
        XCTAssertEqual(try Data(contentsOf: dayOneFile), firstDay, "day 1's file changed")
    }

    private func fixedUTC() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        if let timeZone = TimeZone(secondsFromGMT: 0) { calendar.timeZone = timeZone }
        return calendar
    }

    private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        let calendar = fixedUTC()
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components) ?? Date()
    }

    // MARK: - Offering

    func testTheChipsAreOfferedForAnEligibleTake() {
        XCTAssertTrue(begin())
        XCTAssertEqual(runner.card?.phase, .offered)
        XCTAssertEqual(runner.card?.original, original)
        XCTAssertEqual(runner.card?.versions.count, 1)
        XCTAssertEqual(runner.card?.selectedVersion, RewriteVersion.original(text: original))
        XCTAssertEqual(runner.card?.choices.map(\.title), [
            "Agent prompt", "Concise", "Professional", "Casual", "Gen Z",
        ])
        XCTAssertEqual(runner.card?.destination, "Mail")
        XCTAssertEqual(cards.count, 1)
    }

    func testAShortDictationGetsTheStyleControls() {
        XCTAssertTrue(begin(text: "Send it."))
        XCTAssertEqual(runner.card?.choices.count, RewriteStyle.builtIns.count)
        XCTAssertTrue(runner.card?.showsChips == true)
        XCTAssertEqual(runner.card?.selectedVersion.isOriginal, true)
    }

    /// A long dictation, below the 3,000 character cap, still gets the controls.
    func testALongDictationBelowTheCapGetsTheStyleControls() {
        let long = String(repeating: "Words said in a meeting. ", count: 100)
        XCTAssertLessThan(long.count, RewriteOffer.maximumInputCharacters)
        XCTAssertTrue(begin(text: long))
        XCTAssertEqual(runner.card?.original, long)
        XCTAssertEqual(runner.card?.choices.count, RewriteStyle.builtIns.count)
        XCTAssertTrue(runner.card?.showsChips == true)
    }

    /// The cap is the only length gate that can explain a missing row.
    func testATranscriptOverTheCapGetsNoControls() {
        let tooLong = String(repeating: "a", count: RewriteOffer.maximumInputCharacters + 1)
        XCTAssertFalse(begin(text: tooLong))
        XCTAssertNil(runner.card)
    }

    func testASecureFieldGetsNoChips() {
        fields.secure = true
        XCTAssertTrue(runner.captureAnchor(insertedText: original, at: clock.value) == nil)
        XCTAssertFalse(begin())
        XCTAssertNil(runner.card)
        XCTAssertTrue(cards.isEmpty, "no card was ever offered")
    }

    func testNoKeyMeansNoChipsAndNoAccessibilityCall() {
        factory.keyPresent = false
        // This is the app's order: the offer is decided before the anchor is
        // captured, so an ineligible take never reads the Accessibility API.
        let offered = runner.offersRewrite(
            for: original,
            delivery: .pasted,
            configuration: configuration
        )
        XCTAssertFalse(offered)
        XCTAssertTrue(fields.calls.isEmpty, "the text field was touched: \(fields.calls)")
        XCTAssertFalse(begin(anchor: false))
        XCTAssertNil(runner.card)
    }

    func testAnAssistantThatWasNeverSetUpOffersNoChips() {
        factory.isSetUp = false
        XCTAssertFalse(runner.offersRewrite(
            for: original,
            delivery: .pasted,
            configuration: configuration
        ))
        XCTAssertFalse(begin(anchor: false))
        XCTAssertNil(runner.card)
    }

    func testTheRewriteSwitchTurnsTheChipsOff() {
        var off = configuration
        off.enabled = false
        XCTAssertFalse(runner.offersRewrite(for: original, delivery: .pasted, configuration: off))
        XCTAssertFalse(runner.begin(
            text: original,
            delivery: .pasted,
            destination: "Mail",
            configuration: off,
            anchor: nil
        ))
        XCTAssertNil(runner.card)
    }

    // MARK: - Streaming

    func testTheDraftStreamsIntoTheCardInOrder() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        _ = await wait { self.runner.card?.draft == self.rewritten }
        let streamed = cards.map(\.draft).filter { !$0.isEmpty }
        XCTAssertGreaterThan(streamed.count, 2, "the card never showed a partial rewrite")
        for index in streamed.indices.dropFirst() {
            XCTAssertTrue(
                streamed[index].hasPrefix(streamed[index - 1]),
                "the card did not receive the deltas in order: \(streamed)"
            )
        }
        XCTAssertEqual(streamed.last, rewritten)
        await expectTrue { self.generated() }
    }

    func testGeneratingNeverWritesOrCopies() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertEqual(fields.writes, [], "a generated version wrote to the field")
        XCTAssertEqual(copied, [], "a generated version touched the clipboard")
        XCTAssertEqual(runner.card?.versions.count, 2)
        XCTAssertTrue(runner.card?.selectedVersion.isOriginal == false)
    }

    /// A contracted negation in a formal rewrite still becomes the selected
    /// version, with no verdict carried into history.
    func testAContractedNegationBecomesAVersionWithoutAWarning() async throws {
        let source = "I can't make the call on Friday."
        let answer = "I cannot attend the call on Friday."
        let stream = RewriteStreamSpy(deltas: chunks(of: answer))
        let factory = RewriteFactorySpy(provider: stream)
        let fields = FakeTextFieldAccess(document: source)
        let local = makeRunner(factory: factory, fields: fields)
        let anchor = local.captureAnchor(insertedText: source, at: clock.value)
        XCTAssertTrue(local.begin(
            text: source,
            delivery: .pasted,
            destination: "Mail",
            configuration: configuration,
            anchor: anchor
        ))
        local.choose(.formal, configuration: configuration)
        await expectTrue(
            { local.card?.versions.map(\.text) == [source, answer] },
            "the finished rewrite did not become a version"
        )
        XCTAssertEqual(local.card?.selectedVersion.text, answer)
        XCTAssertEqual(local.card?.phase, .offered)
        let snapshot = try XCTUnwrap(local.card.flatMap(RewriteSnapshot.init(card:)))
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertFalse(
            String(decoding: data, as: UTF8.self).contains("warning"),
            "the version carried a check verdict"
        )
    }

    func testTheRequestCarriesNoToolsAndWrapsTheTranscript() async {
        XCTAssertTrue(begin())
        runner.choose(.formal, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertEqual(stream.callCount, 1)
        XCTAssertEqual(stream.lastTools, [], "a rewrite may never call a tool")
        let messages = stream.lastMessages ?? []
        XCTAssertEqual(messages.first?.role, .system)
        XCTAssertTrue(messages.first?.text.contains(RewriteStyleID.formal.template) == true)
        XCTAssertTrue(messages.first?.text.hasPrefix(RewritePrompt.cleanupInstruction) == true)
        XCTAssertTrue(messages.first?.text.hasSuffix(RewritePrompt.dataBoundary) == true)
        XCTAssertEqual(messages.last?.role, .user)
        XCTAssertEqual(messages.last?.text, "<transcript>\n" + original + "\n</transcript>")
    }

    func testTheTemperatureIsTheRewriteTemperature() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertEqual(factory.temperatures, [0.2])
        XCTAssertEqual(stream.lastModel, factory.modelName)
    }

    // MARK: - Versions

    func testASecondStyleReceivesTheSameOriginal() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        runner.choose(.formal, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 3 }
        XCTAssertEqual(factory.makeCount, 2)
        let messages = stream.lastMessages ?? []
        XCTAssertEqual(
            messages.last?.text,
            "<transcript>\n" + original + "\n</transcript>",
            "the second request did not receive the original"
        )
        XCTAssertEqual(runner.card?.versions.map(\.id), [0, 1, 2])
        XCTAssertEqual(runner.card?.versions.map(\.title), ["Original", "Concise", "Professional"])
        XCTAssertEqual(runner.card?.selectedVersion.title, "Professional")
    }

    func testBothResultsAreRetainedInOrder() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        runner.choose(.formal, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 3 }
        XCTAssertEqual(runner.card?.versions.map(\.text), [original, rewritten, rewritten])
        XCTAssertEqual(runner.card?.versions.map(\.id), [0, 1, 2])
        XCTAssertEqual(runner.card?.selectedIndex, 2)
    }

    func testRepeatSameStyleKeepsDistinctVersions() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 2 }
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 3 }
        let versions = runner.card?.versions ?? []
        XCTAssertEqual(versions.map(\.id), [0, 1, 2])
        XCTAssertEqual(versions.filter { $0.styleID == "concise" }.map(\.ordinal), [1, 2])
        XCTAssertEqual(versions.last?.label, "Concise 2")
        XCTAssertEqual(stream.callCount, 2, "the repeat did not ask the service again")
    }

    func testSelectingAnExistingStyleDoesNotRegenerate() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        let calls = stream.callCount
        runner.selectStyle(.concise, configuration: configuration)
        XCTAssertEqual(stream.callCount, calls, "selecting an existing style asked again")
        XCTAssertEqual(runner.card?.selectedVersion.id, 1)
        XCTAssertEqual(runner.card?.versions.count, 2)
    }

    func testSelectingAStyleThatNeverRanStartsOneRequest() async {
        XCTAssertTrue(begin())
        runner.selectStyle(.formal, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertEqual(stream.callCount, 1)
        XCTAssertEqual(runner.card?.selectedVersion.styleID, "formal")
    }

    func testRerunAppendsAnotherVersionOfTheSelectedStyle() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        runner.rerun(configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 3 }
        XCTAssertEqual(stream.callCount, 2)
        XCTAssertEqual(runner.card?.versions.last?.styleID, "concise")
        XCTAssertEqual(runner.card?.versions.last?.ordinal, 2)
    }

    func testNavigationNeverRegeneratesAndStopsAtTheEnds() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertEqual(runner.card?.selectedVersion.id, 1)
        XCTAssertFalse(runner.card?.canGoNext == true)
        runner.selectNext()
        XCTAssertEqual(runner.card?.selectedVersion.id, 1, "next moved past the last version")
        runner.selectPrevious()
        XCTAssertEqual(runner.card?.selectedVersion.id, 0)
        runner.selectPrevious()
        XCTAssertEqual(runner.card?.selectedVersion.id, 0, "previous moved past the original")
        runner.selectNext()
        XCTAssertEqual(runner.card?.selectedVersion.id, 1)
        XCTAssertEqual(stream.callCount, 1, "navigation asked the service again")
    }

    func testSelectingAVersionDoesNotWriteOrCopy() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        runner.select(versionID: 1)
        runner.selectPrevious()
        runner.selectNext()
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
        XCTAssertEqual(runner.card?.versions.count, 2)
    }

    // MARK: - Delivery

    func testCopySelectedCopiesTheChosenVersionAndKeepsTheCard() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        let text = runner.card?.selectedVersion.text ?? ""
        XCTAssertTrue(runner.copySelected(text))
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(fields.writes, [], "Copy wrote to the field")
        XCTAssertEqual(runner.card?.versions.count, 2)
        XCTAssertEqual(runner.card?.selectedVersion.id, 1)
        if case .copied(let id) = runner.card?.phase {
            XCTAssertEqual(id, 1)
        } else {
            XCTFail("phase was \(String(describing: runner.card?.phase))")
        }
    }

    func testCopyRejectsTextThatIsNotTheSelectedVersion() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertFalse(runner.copySelected("Some other text"))
        XCTAssertEqual(copied, [])
    }

    /// The editor that reports a readable field, accepts the write and drops
    /// it, which is the VS Code case the owner saw. A card Paste must send the
    /// command and leave the field alone.
    func testAPasteIntoAReadableFieldSendsTheCommandAndNeverWritesTheField() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-paste-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        // The frontmost app exposes a readable focused field, as VS Code did.
        XCTAssertNotNil(fields.focusedField(), "the readable focused field is the scenario")

        let outcome = await runner.pasteSelectedOutcome(versionID: 1, take: runner.currentTake)

        XCTAssertEqual(outcome, .pastedByCommand, "the readable field path was taken")
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            sender.clipboardAtCall,
            [rewritten],
            "the clipboard did not hold the version when the command went out"
        )
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(runner.card?.phase, .applied(versionID: 1))
        XCTAssertEqual(runner.card?.deliveryDestination, "Mail")
        XCTAssertNil(runner.card?.note)

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertTrue(
            lines.contains { $0.contains("\"event\":\"rewrite.version.pastedByCommand\"") },
            "no rewrite.version.pastedByCommand line was written"
        )
        XCTAssertFalse(
            lines.contains { $0.contains("\"event\":\"rewrite.paste.fallback\"") },
            "the paste logged a clipboard fallback"
        )
    }

    func testPasteSelectedSendsTheCommandInsteadOfWritingTheField() async {
        // The take has an anchor covering the original transcript and a
        // readable field holds a caret at 5. Paste sends the command and
        // leaves the field alone.
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        fields.selection = NSRange(location: 5, length: 0)

        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertTrue(pasted)

        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            sender.clipboardAtCall,
            [rewritten],
            "the clipboard did not hold the version when the command went out"
        )
        XCTAssertEqual(fields.writes, [], "the card paste wrote into the readable field")
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(runner.card?.versions.count, 2)
        XCTAssertEqual(runner.card?.canUndo, false, "a cursor paste cannot undo to unknown prior text")
        XCTAssertEqual(runner.card?.phase, .applied(versionID: 1))
    }

    func testPasteUsesTheChosenVersionAtTheCursor() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 2 }
        runner.choose(.formal, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 3 }
        runner.select(versionID: 1)
        fields.selection = NSRange(location: 0, length: (original as NSString).length)

        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertTrue(pasted)
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            sender.clipboardAtCall,
            [rewritten],
            "the latest version was put on the clipboard instead"
        )
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(runner.card?.versions.map(\.text), [original, rewritten, rewritten])
        XCTAssertEqual(runner.card?.canUndo, false)
    }

    func testPasteReplacesTheCurrentSelection() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        let selection = NSRange(location: 4, length: 10)
        fields.selection = selection

        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertTrue(pasted)
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(sender.clipboardAtCall, [rewritten])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
    }

    func testCopiedTakeCanPasteAtTheCursor() async {
        XCTAssertTrue(begin(anchor: false, delivery: .copied))
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        fields.selection = NSRange(location: 0, length: 0)

        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertTrue(pasted)
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(sender.clipboardAtCall, [rewritten])
        XCTAssertEqual(fields.writes, [], "the card paste wrote into the readable field")
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
    }

    func testPasteWithChangedFocusCopiesAndNeverWrites() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        // The focus moved to another application's element after the take.
        fields.focused = false
        fields.elementOwner = FocusedElementOwner(processIdentifier: 78, isSecure: false)
        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertFalse(pasted)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to an app that does not hold the focus")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(runner.card?.note, RewriteCard.pasteFailedNote)
        if case .copied = runner.card?.phase {} else {
            XCTFail("phase was \(String(describing: runner.card?.phase))")
        }
    }

    func testPasteRejectsAFieldNotOwnedByTheFrontmostApp() async {
        let local = makeRunner(frontmost: { 99 })
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        // The focused element belongs to the field's app, not the frontmost one.
        fields.elementOwner = FocusedElementOwner(processIdentifier: 42, isSecure: false)
        let text = local.card?.selectedVersion.text ?? ""
        let pasted = await local.pasteSelected(text)
        XCTAssertFalse(pasted)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to an app that does not hold the focus")
        XCTAssertEqual(fields.writes, [], "a version was written into a field another app owns")
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
    }

    func testExplicitPasteMayTargetAnotherAppOwnedByTheFrontmostProcess() async {
        let local = makeRunner(applicationName: { _ in "Notes" })
        fields.bundleIdentifier = "com.apple.Notes"
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        fields.selection = NSRange(location: 0, length: 0)
        let text = local.card?.selectedVersion.text ?? ""
        let pasted = await local.pasteSelected(text)
        XCTAssertTrue(pasted)
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(sender.clipboardAtCall, [rewritten])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(local.card?.deliveryDestination, "Notes")
    }

    func testPasteRejectsDotOwnProcess() async {
        let local = makeRunner(ownProcessIdentifier: 42)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        let text = local.card?.selectedVersion.text ?? ""
        let pasted = await local.pasteSelected(text)
        XCTAssertFalse(pasted)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to Dot itself")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
    }

    func testPasteRejectsASecureField() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        fields.secure = true
        fields.elementOwner = FocusedElementOwner(processIdentifier: 42, isSecure: true)
        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertFalse(pasted)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent into a password field")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(runner.card?.note, RewriteCard.pasteFailedNote)
    }

    /// With no field to read and no frontmost application to paste into, the
    /// version goes to the clipboard and no keystroke is sent.
    func testPasteWithNoFieldAndNoFrontmostAppCopies() async {
        let local = makeRunner(frontmost: { nil })
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        fields.hasFocusedField = false
        let text = local.card?.selectedVersion.text ?? ""
        let pasted = await local.pasteSelected(text)
        XCTAssertFalse(pasted)
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
        XCTAssertEqual(sender.callCount, 0)
    }

    func testPasteIsRefusedWhileADraftStreams() async {
        let slow = RewriteStreamSpy(deltas: chunks(of: rewritten), milliseconds: 20, holdsOpen: true)
        let slowFactory = RewriteFactorySpy(provider: slow)
        let local = makeRunner(factory: slowFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.draft.isEmpty == false }
        let text = local.card?.selectedVersion.text ?? ""
        let pasted = await local.pasteSelected(text)
        XCTAssertFalse(pasted)
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
        XCTAssertTrue(local.card?.canDeliverSelected == false)
    }

    func testPasteRejectsTextThatIsNotTheSelectedVersion() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        let pasted = await runner.pasteSelected("Some other text")
        XCTAssertFalse(pasted)
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
    }

    func testPastingTheOriginalAtTheCursorUsesTheCurrentSelection() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        runner.select(versionID: 0)
        fields.selection = NSRange(location: 5, length: 0)
        let text = runner.card?.selectedVersion.text ?? ""
        let pasted = await runner.pasteSelected(text)
        XCTAssertTrue(pasted)

        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            sender.clipboardAtCall,
            [original],
            "the clipboard did not hold the original when the command went out"
        )
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(runner.card?.canUndo, false)
        XCTAssertEqual(runner.card?.versions.count, 2)
    }

    // MARK: - The paste command

    /// A runner whose take has one finished version and whose focused element
    /// is not a readable text field.
    private func noFieldRunner(
        frontmost: @escaping () -> Int32? = { 77 },
        applicationName: @escaping (Int32) -> String? = { _ in "Code" },
        accessibilityGranted: @escaping () -> Bool = { true },
        bundleIdentifier: @escaping (Int32) -> String? = { _ in "com.example.frontmost" },
        ownProcessIdentifier: Int32 = 1_000_000
    ) async -> RewriteRunner {
        let local = makeRunner(
            frontmost: frontmost,
            ownProcessIdentifier: ownProcessIdentifier,
            applicationName: applicationName,
            accessibilityGranted: accessibilityGranted,
            bundleIdentifier: bundleIdentifier
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        fields.hasFocusedField = false
        return local
    }

    func testPasteWithoutAReadableFieldSendsThePasteCommand() async {
        let local = await noFieldRunner()

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .pastedByCommand)
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            sender.clipboardAtCall,
            [rewritten],
            "the clipboard did not hold the version when the command went out"
        )
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(fields.writes, [], "the command path wrote through Accessibility")
        XCTAssertEqual(
            fields.calls.filter { $0 != "focusedField" && $0 != "focusedElementOwner" },
            [],
            "the command path called the field"
        )
        XCTAssertEqual(local.card?.phase, .applied(versionID: 1))
        XCTAssertNil(local.card?.note)
        XCTAssertEqual(local.card?.canUndo, false)
        XCTAssertEqual(local.card?.deliveryDestination, "Code")
    }

    func testPasteWithoutAReadableFieldWhoseOwnerIsTheFrontmostAppSendsThePasteCommand() async {
        let local = await noFieldRunner()
        fields.elementOwner = FocusedElementOwner(processIdentifier: 77, isSecure: false)

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .pastedByCommand)
        XCTAssertEqual(sender.callCount, 1)
        XCTAssertEqual(sender.clipboardAtCall, [rewritten])
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(local.card?.phase, .applied(versionID: 1))
    }

    func testPasteWithoutAFieldAndWithoutAccessibilityCopies() async {
        let local = await noFieldRunner(accessibilityGranted: { false })

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command went out without the permission")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
        if case .copied(let id) = local.card?.phase {
            XCTAssertEqual(id, 1)
        } else {
            XCTFail("phase was \(String(describing: local.card?.phase))")
        }
    }

    func testPasteWithoutAFieldAndWithoutAFrontmostAppCopies() async {
        let local = await noFieldRunner(frontmost: { nil })

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0)
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
        if case .copied(let id) = local.card?.phase {
            XCTAssertEqual(id, 1)
        } else {
            XCTFail("phase was \(String(describing: local.card?.phase))")
        }
    }

    func testPasteWithoutAFieldWithDotFrontmostCopies() async {
        let local = await noFieldRunner(frontmost: { 1_000_000 })

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to Dot itself")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
    }

    func testPasteWithoutAFieldWithDotsBundleFrontmostCopies() async {
        let local = await noFieldRunner(bundleIdentifier: { _ in "com.example.dot" })

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to Dot's own bundle")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
    }

    func testPasteWithoutAFieldWithASecureFocusedElementCopies() async {
        let local = await noFieldRunner()
        fields.elementOwner = FocusedElementOwner(processIdentifier: 77, isSecure: true)

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent into a password field")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
    }

    func testPasteWithoutAFieldWithTheFocusedElementInAnotherAppCopies() async {
        let local = await noFieldRunner()
        fields.elementOwner = FocusedElementOwner(processIdentifier: 78, isSecure: false)

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to an app that does not hold the focus")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
    }

    func testPasteWithoutAFieldWhenTheCommandIsRefusedCopies() async {
        let local = await noFieldRunner()
        sender.succeeds = false

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 1)
        XCTAssertEqual(sender.clipboardAtCall, [rewritten])
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(local.card?.note, RewriteCard.pasteFailedNote)
        if case .copied(let id) = local.card?.phase {
            XCTAssertEqual(id, 1)
        } else {
            XCTFail("phase was \(String(describing: local.card?.phase))")
        }
    }

    /// A secure focused element never gets the paste command.
    func testAPasteIntoASecureReadableFieldNeverSendsTheCommand() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        fields.secure = true
        fields.elementOwner = FocusedElementOwner(processIdentifier: 42, isSecure: true)

        let outcome = await runner.pasteSelectedOutcome(versionID: 1, take: runner.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent into a password field")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(copied, [rewritten])
        XCTAssertEqual(runner.card?.note, RewriteCard.pasteFailedNote)
    }

    func testAPasteIntoAReadableFieldOfAnotherAppNeverSendsTheCommand() async {
        let local = makeRunner(frontmost: { 99 })
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        fields.elementOwner = FocusedElementOwner(processIdentifier: 42, isSecure: false)

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 0, "a paste command was sent to an app that does not hold the focus")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(fields.setTextCount, 0, "the card paste wrote into the field")
        XCTAssertEqual(copied, [rewritten])
    }

    func testPasteByCommandLeavesANewTakeAlone() async {
        let local = await noFieldRunner()
        let other = "A different take entirely, said later in the day."
        sender.during = { [weak self] in
            guard let self else { return }
            XCTAssertTrue(self.begin(runner: local, text: other, anchor: false))
        }

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .pastedByCommand)
        XCTAssertEqual(local.card?.original, other)
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertNil(local.card?.note, "the new take's card reported the old paste")
        XCTAssertNil(local.card?.deliveryDestination)
        XCTAssertEqual(local.card?.versions.count, 1)
    }

    func testPasteByCommandLeavesAChangedSelectionAlone() async {
        let local = await noFieldRunner()
        sender.during = { local.select(versionID: 0) }

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .pastedByCommand)
        XCTAssertEqual(local.card?.selectedVersionID, 0)
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertNil(local.card?.note)
        XCTAssertNil(local.card?.deliveryDestination)
        XCTAssertEqual(local.card?.canUndo, false)
    }

    /// A refused command after the card moved on leaves the new card alone and
    /// says on the log line that the card had changed.
    func testARefusedCommandAfterTheCardChangedLeavesTheNewCardAlone() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-paste-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        let local = await noFieldRunner()
        let other = "A different take entirely, said later in the day."
        sender.succeeds = false
        sender.during = { [weak self] in
            guard let self else { return }
            XCTAssertTrue(self.begin(runner: local, text: other, anchor: false))
        }

        let outcome = await local.pasteSelectedOutcome(versionID: 1, take: local.currentTake)

        XCTAssertEqual(outcome, .fallbackCopied)
        XCTAssertEqual(sender.callCount, 1)
        XCTAssertEqual(local.card?.original, other)
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertNil(local.card?.note, "the new take's card reported the old paste")
        XCTAssertNil(local.card?.deliveryDestination)
        XCTAssertEqual(local.card?.versions.count, 1)

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let line = try XCTUnwrap(
            text.split(separator: "\n").map(String.init)
                .first { $0.contains("\"event\":\"rewrite.paste.fallback\"") },
            "no rewrite.paste.fallback line was written"
        )
        XCTAssertTrue(line.contains("\"reason\":\"command_failed\""), line)
        XCTAssertTrue(line.contains("\"card_changed\":true"), line)
    }

    // MARK: - A card that moves on during a paste

    private enum Move: CaseIterable {
        case anotherVersion, rewrite, newTake
    }

    private enum Moment: CaseIterable {
        case duringTheAsk, duringTheSend, duringAFailedSend
    }

    /// Whatever the click was made on has gone, so the card that is there now
    /// hears nothing of the paste, and a running rewrite keeps its deadline.
    func testAPasteWritesNothingOnACardThatMovedOn() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-moved-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }
        for move in Move.allCases {
            for moment in Moment.allCases {
                let name = "\(move), \(moment)"
                let logURL = directory.appendingPathComponent("\(UUID().uuidString).jsonl")
                XCTAssertTrue(Log.shared.openFile(at: logURL), name)
                try await assertNothingWritten(after: move, at: moment, logURL: logURL, name)
            }
        }
    }

    private func assertNothingWritten(
        after move: Move,
        at moment: Moment,
        logURL: URL,
        _ name: String
    ) async throws {
        let factory = RewriteFactorySpy(provider: RewriteStreamSpy(deltas: chunks(of: rewritten)))
        let fields = FakeTextFieldAccess(document: original)
        let sender = FakePasteSender()
        sender.succeeds = moment != .duringAFailedSend
        var duringTheAsk: @MainActor () -> Void = {}
        let local = makeRunner(
            factory: factory,
            fields: fields,
            timing: RewriteRunner.Timing(total: 1.5, firstToken: 1, failureNote: 5),
            sender: sender,
            accessibilityGranted: {
                duringTheAsk()
                // Refused during the ask, so that an early refusal is what writes.
                return moment != .duringTheAsk
            }
        )
        XCTAssertTrue(begin(runner: local), name)
        local.choose(.concise, configuration: configuration)
        await expectTrue({ self.generated(local) }, name)
        fields.hasFocusedField = false
        let clicked = try XCTUnwrap(local.card?.selectedVersion, name)
        let change: @MainActor () -> Void = { [unowned self] in
            switch move {
            case .anotherVersion:
                local.select(versionID: 0)
            case .rewrite:
                factory.queue = [RewriteStreamSpy(deltas: ["Half an"], holdsOpen: true)]
                local.choose(.concise, configuration: configuration)
            case .newTake:
                XCTAssertTrue(local.restore(
                    original: "A different take entirely, said later in the day.",
                    saved: RewriteSnapshot(
                        versions: [RewriteVersion(
                            id: clicked.id, origin: clicked.origin, title: clicked.title, text: "Later."
                        )],
                        selectedVersionID: clicked.id
                    ),
                    configuration: configuration
                ), name)
            }
        }
        if moment == .duringTheAsk {
            duringTheAsk = change
        } else {
            sender.during = change
        }

        let outcome = await local.pasteSelectedOutcome(versionID: clicked.id, take: local.currentTake)

        XCTAssertEqual(outcome, moment == .duringTheSend ? .pastedByCommand : .fallbackCopied, name)
        XCTAssertEqual(copied.last, clicked.text, name)
        XCTAssertNil(local.card?.note, "\(name): the card was written on")
        XCTAssertEqual(local.card?.isStreaming, move == .rewrite, "\(name): the card was written on")
        if move != .rewrite {
            XCTAssertEqual(local.card?.phase, .offered, "\(name): the card was written on")
        }
        Log.shared.flush()
        let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").map(String.init)
        let said = moment == .duringTheSend ? "\"reason\":\"card_changed\"" : "\"card_changed\":true"
        XCTAssertTrue(lines.contains { $0.contains(said) }, "\(name): \(lines)")
        if move == .rewrite {
            await expectTrue({ local.card?.isStreaming == false }, "\(name): the deadline lost the stream")
        }
    }

    /// Every paste that falls back to the clipboard says why in the log, the
    /// sent command says the version went out by Command-V, and no line
    /// carries the words.
    func testEveryPasteFallbackAndTheCommandPasteLogTheirReason() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-paste-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        /// Starts a fresh take with the fakes back in their neutral state.
        func startTake(_ local: RewriteRunner) async {
            fields.hasFocusedField = true
            fields.secure = false
            fields.elementOwner = nil
            fields.selection = NSRange(location: 0, length: 0)
            XCTAssertTrue(begin(runner: local))
            local.choose(.concise, configuration: configuration)
            await expectTrue { self.generated(local) }
        }

        // One scenario for every refusal.
        let noAccess = makeRunner(frontmost: { 77 }, accessibilityGranted: { false })
        await startTake(noAccess)
        fields.hasFocusedField = false
        let refused = await noAccess.pasteSelectedOutcome(versionID: 1, take: noAccess.currentTake)
        XCTAssertEqual(refused, .fallbackCopied, "the missing permission did not fall back")

        let noFront = makeRunner(frontmost: { nil })
        await startTake(noFront)
        fields.hasFocusedField = false
        let orphaned = await noFront.pasteSelectedOutcome(versionID: 1, take: noFront.currentTake)
        XCTAssertEqual(orphaned, .fallbackCopied, "the missing frontmost app did not fall back")

        let dotFront = makeRunner(frontmost: { 1_000_000 })
        await startTake(dotFront)
        fields.hasFocusedField = false
        let atDot = await dotFront.pasteSelectedOutcome(versionID: 1, take: dotFront.currentTake)
        XCTAssertEqual(atDot, .fallbackCopied, "Dot being frontmost did not fall back")

        let command = makeRunner(frontmost: { 77 }, applicationName: { _ in "Code" })
        await startTake(command)
        fields.hasFocusedField = false
        fields.elementOwner = FocusedElementOwner(processIdentifier: 77, isSecure: true)
        let secureFocus = await command.pasteSelectedOutcome(versionID: 1, take: command.currentTake)
        XCTAssertEqual(secureFocus, .fallbackCopied, "the secure focused element did not fall back")

        await startTake(command)
        fields.hasFocusedField = false
        fields.elementOwner = FocusedElementOwner(processIdentifier: 78, isSecure: false)
        let otherFocus = await command.pasteSelectedOutcome(versionID: 1, take: command.currentTake)
        XCTAssertEqual(otherFocus, .fallbackCopied, "the focus in another app did not fall back")

        await startTake(command)
        fields.hasFocusedField = false
        sender.succeeds = false
        let commandRefused = await command.pasteSelectedOutcome(
            versionID: 1,
            take: command.currentTake
        )
        XCTAssertEqual(commandRefused, .fallbackCopied, "the refused command did not fall back")
        sender.succeeds = true

        // The command itself, which logs its own event.
        await startTake(command)
        fields.hasFocusedField = false
        let sent = await command.pasteSelectedOutcome(versionID: 1, take: command.currentTake)
        XCTAssertEqual(sent, .pastedByCommand, "the command path did not paste")

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        func reasons(_ event: String) -> [String] {
            lines.filter { $0.contains("\"event\":\"\(event)\"") }.compactMap { line in
                guard let start = line.range(of: "\"reason\":\"") else { return nil }
                let rest = line[start.upperBound...]
                guard let end = rest.firstIndex(of: "\"") else { return nil }
                return String(rest[..<end])
            }
        }
        XCTAssertEqual(
            reasons("rewrite.paste.fallback").sorted(),
            [
                "accessibility_missing",
                "command_failed",
                "dot_frontmost",
                "focus_in_other_app",
                "focused_secure",
                "no_frontmost_app",
            ],
            "a fallback reason was missing or logged twice"
        )
        XCTAssertEqual(
            lines.filter { $0.contains("\"event\":\"rewrite.version.pastedByCommand\"") }.count,
            1,
            "the command success was not logged once"
        )
        XCTAssertEqual(
            reasons("rewrite.version.pastedByCommand"),
            [],
            "the command success line carried a reason"
        )
        for line in lines {
            XCTAssertFalse(
                line.contains(rewritten),
                "a log line carried the version's words: \(line)"
            )
            XCTAssertFalse(
                line.contains(original),
                "a log line carried the transcript's words: \(line)"
            )
        }
    }

    // MARK: - The reason a rewrite was refused

    /// What OpenCode Go answers when the weekly allowance is spent.
    ///
    /// The message names the way out: wait for the reset, or have an owner turn
    /// on Use balance. The card has one line for it and the log has one line.
    private static let openCodeRefusal = "OpenCode Go usage limit reached (weekly, resets in 3d 13h). To keep going now, an owner or admin can turn on Use balance at https://opencode.ai/console/org_X/go (it switches back to your Go allowance when the limit resets)."

    /// The card names the service's reason for a 429 instead of the generic
    /// sentence, and the reason is the first sentence of what the service said.
    func testAFourTwoNineRefusalShowsTheServiceReasonOnTheCard() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.cards.contains { $0.note != nil } }
        XCTAssertEqual(
            cards.compactMap(\.note).last,
            "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h)."
        )
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertEqual(local.card?.versions.count, 1, "a refused rewrite became a version")
    }

    /// A refusal with no body still names the status, so a spent allowance can
    /// be told from a key the service does not accept.
    func testARefusalWithoutAMessageNamesTheStatus() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 401, message: nil)
        )
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, "Rewrite refused (HTTP 401).")
    }

    /// A service Dot never reached is a different sentence from a refusal: the
    /// request arrived nowhere, so there is no reason to quote.
    func testAnUnreachableServiceSaysSoOnTheCard() async {
        let failing = RewriteStreamSpy(deltas: [], error: ProviderError.transport("offline"))
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, "Couldn't reach the service for the rewrite.")
    }

    /// The reason outlasts the note a generic failure leaves, because it is the
    /// only place Dot says what to do about the refusal.
    func testTheRefusalNoteOutlastsTheFailureNote() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(
            factory: RewriteFactorySpy(provider: failing),
            timing: RewriteRunner.Timing(
                total: 2,
                firstToken: 1,
                failureNote: 0.05,
                reasonNote: 0.3
            )
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(
            local.card?.note,
            "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h).",
            "the refusal note went when the failure note's time ran out"
        )
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(local.card?.note, "the refusal note stayed past its own time")
    }

    /// An error Dot did not raise itself keeps the generic sentence and the
    /// failure note's own time: there is no reason in it to repeat.
    func testAnUnknownErrorKeepsTheGenericNoteAndTheFailureTime() async {
        let failing = RewriteStreamSpy(deltas: [], error: UnrecognisedFailure())
        let local = makeRunner(
            factory: RewriteFactorySpy(provider: failing),
            timing: RewriteRunner.Timing(
                total: 2,
                firstToken: 1,
                failureNote: 0.05,
                reasonNote: 0.3
            )
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, RewriteCard.failureNote)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(local.card?.note, "an unknown error's note stayed for the reason's time")
    }

    /// A failure Dot has no explanation for.
    private struct UnrecognisedFailure: Error {}

    /// The log keeps the status and the reason a refusal came with, and never
    /// the words that were being rewritten.
    func testARefusalWritesTheStatusAndTheServiceReasonToTheLog() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-refusal-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let line = try XCTUnwrap(
            text.split(separator: "\n").map(String.init)
                .first { $0.contains("\"event\":\"rewrite.attempt.failed\"") },
            "no rewrite.attempt.failed line was written"
        )
        XCTAssertTrue(line.contains("\"reason\":\"rejected\""), line)
        XCTAssertTrue(line.contains("\"status\":429"), line)
        XCTAssertTrue(
            line.contains("\"detail\":\"OpenCode Go usage limit reached"),
            "the service's reason was not logged: \(line)"
        )
        XCTAssertTrue(line.contains("\"style\":\"concise\""), line)
        XCTAssertTrue(line.contains("\"model\":\"claude-3-5-haiku-20241022\""), line)
        XCTAssertFalse(line.contains(original), "a log line carried the transcript's words: \(line)")
    }

    /// An answer with nothing in it is logged as its own reason: nothing went
    /// wrong with the service, and the card still only says the rewrite did not
    /// finish.
    func testAnEmptyAnswerIsLoggedAndKeepsTheFailureNote() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-empty-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        let empty = RewriteStreamSpy(deltas: [])
        let local = makeRunner(
            factory: RewriteFactorySpy(provider: empty),
            timing: RewriteRunner.Timing(
                total: 2,
                firstToken: 1,
                failureNote: 0.05,
                reasonNote: 0.3
            )
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, RewriteCard.failureNote)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(local.card?.note, "the empty answer's note stayed for the reason's time")

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let line = try XCTUnwrap(
            text.split(separator: "\n").map(String.init)
                .first { $0.contains("\"event\":\"rewrite.attempt.failed\"") },
            "no rewrite.attempt.failed line was written"
        )
        XCTAssertTrue(line.contains("\"reason\":\"empty_answer\""), line)
        XCTAssertTrue(line.contains("\"style\":\"formal\""), line)
        XCTAssertTrue(line.contains("\"model\":\"claude-3-5-haiku-20241022\""), line)
        XCTAssertFalse(line.contains("\"status\""), "an empty answer carried an HTTP status: \(line)")
    }

    /// Every kind of provider failure has its own name in the log, and the
    /// detail is what the service said or the error's own type.
    func testEveryProviderFailureIsNamedInItsLogFields() {
        let refusal = RewriteRunner.failureFields(
            for: ProviderError.rejected(status: 503, message: "overloaded"),
            style: "concise",
            model: "a-model"
        )
        XCTAssertEqual(logText(refusal["reason"]), "rejected")
        XCTAssertEqual(logText(refusal["status"]), "503")
        XCTAssertEqual(logText(refusal["detail"]), "overloaded")

        let silentRefusal = RewriteRunner.failureFields(
            for: ProviderError.rejected(status: 401, message: nil),
            style: "concise",
            model: "a-model"
        )
        XCTAssertEqual(logText(silentRefusal["reason"]), "rejected")
        XCTAssertEqual(logText(silentRefusal["status"]), "401")
        XCTAssertNil(logText(silentRefusal["detail"]), "a refusal with no body logged a detail")

        // A service or a transport can repeat a credential it was sent. Every
        // detail goes through the same redaction a refusal's message does.
        let credential = "sk-" + String(repeating: "a1B2c3D4e5", count: 4)
        XCTAssertEqual(credential.count, 43)
        let cases: [(ProviderError, String, String?)] = [
            (.transport("offline"), "transport", "offline"),
            (.missingCredential("Add a key."), "missing_credential", "Add a key."),
            (
                .invalidResponse("the service echoed \(credential)"),
                "invalid_response",
                "the service echoed [redacted]"
            ),
            (.unavailable("There is no provider."), "unavailable", "There is no provider."),
            (.unsupported("This provider needs macOS 15."), "unsupported", "This provider needs macOS 15."),
            (.noSpeech, "no_speech", nil),
        ]
        for (error, reason, detail) in cases {
            let fields = RewriteRunner.failureFields(for: error, style: "formal", model: "a-model")
            XCTAssertEqual(logText(fields["reason"]), reason, "\(error)")
            XCTAssertEqual(logText(fields["detail"]), detail, "\(error)")
            XCTAssertNil(logText(fields["status"]), "\(error) logged a status")
            XCTAssertEqual(logText(fields["style"]), "formal", "\(error)")
            XCTAssertEqual(logText(fields["model"]), "a-model", "\(error)")
            XCTAssertFalse(
                (logText(fields["detail"]) ?? "").contains(credential),
                "\(error) logged a credential: \(logText(fields["detail"]) ?? "")"
            )
            XCTAssertFalse(
                (logText(fields["detail"]) ?? "").contains("a1B2c3D4e5"),
                "\(error) logged part of a credential"
            )
        }

        let unknown = RewriteRunner.failureFields(
            for: UnrecognisedFailure(),
            style: "concise",
            model: "a-model"
        )
        XCTAssertEqual(logText(unknown["reason"]), "error")
        XCTAssertEqual(logText(unknown["detail"]), "UnrecognisedFailure")
        XCTAssertNil(logText(unknown["status"]))
    }

    /// A log field as text, so a field can be compared without a conformance
    /// added to the logger's own value type.
    private func logText(_ value: LogValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let text): return text
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .bool(let flag): return String(flag)
        case .null: return nil
        }
    }

    // MARK: - The note's kind, its retry and its countdown

    /// The retry on a note runs the style again, whatever versions it has.
    ///
    /// The note's retry is not a click on the style's chip: a chip click
    /// selects the version the style already produced. A rerun of Concise that
    /// failed with a 503 offers a retry, and the retry asks the service again:
    /// one more attempt and one more version, with the version the person was
    /// reading still in the list.
    func testTheRetryOnAFailedNoteRunsTheStyleAgainAndAppendsOneVersion() async {
        let first = RewriteStreamSpy(deltas: [rewritten])
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 503, message: "overloaded")
        )
        let retried = RewriteStreamSpy(deltas: [formal])
        let factory = RewriteFactorySpy(provider: first)
        factory.queue = [failing, retried]
        let local = makeRunner(factory: factory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        XCTAssertEqual(local.card?.versions.count, 2, "the first rewrite did not append a version")

        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note == "Rewrite refused: overloaded" }
        XCTAssertEqual(local.card?.noteRetryStyleID, RewriteStyle.concise.id)
        XCTAssertEqual(local.card?.versions.count, 2, "a failed rerun appended a version")

        // What the strip's retry does: `retryNote` names the style and the app
        // runs it again, always appending. On a26420a the retry was the style
        // chip's action, which selects the version the style already produced.
        local.choose(.concise, configuration: configuration)
        await expectTrue(
            { factory.makeCount == 3 && local.card?.versions.count == 3 },
            "the retry did not ask the service again and append a version"
        )
        XCTAssertEqual(local.card?.versions.count, 3, "the retry did not append exactly one version")
        XCTAssertEqual(local.card?.versions.last?.styleID, RewriteStyle.concise.id)
        XCTAssertEqual(local.card?.versions.last?.text, formal)
    }

    /// The retry the HUD offers runs the style again from the action itself.
    ///
    /// This starts where the click does: the action the delegate installs on
    /// the HUD, invoked with the id the strip carries. Concise already has a
    /// version, so the action must ask the service again and append one
    /// version, rather than select the version the style's chip would select.
    func testTheHUDsRetryActionRunsTheStyleAgain() async throws {
        let first = RewriteStreamSpy(deltas: [rewritten])
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 503, message: "overloaded")
        )
        let retried = RewriteStreamSpy(deltas: [formal])
        let factory = RewriteFactorySpy(provider: first)
        factory.queue = [failing, retried]
        let local = makeRunner(factory: factory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        XCTAssertEqual(local.card?.versions.count, 2, "the first rewrite did not append a version")

        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note == "Rewrite refused: overloaded" }
        XCTAssertEqual(local.card?.noteRetryStyleID, RewriteStyle.concise.id)
        XCTAssertEqual(factory.makeCount, 2)
        XCTAssertEqual(local.card?.versions.count, 2, "a failed rerun appended a version")

        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-retry-action-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A service on this Mac needs no key, so the action runs the style
        // without an access explanation an offscreen test cannot answer.
        var config = DotConfig.default
        config.assistant.chat = AssistantSettings(providerID: "ollama", model: "llama3.2")
        let hud = HUD(offscreen: true)
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: directory.appendingPathComponent("history.json"),
            readsStoredConfiguration: false,
            configuration: config
        )
        delegate.setRewriteRunnerForTesting(local)
        delegate.installHUDActions()

        hud.actions.retryNote?(RewriteStyle.concise.id)
        await expectTrue(
            { factory.makeCount == 3 && local.card?.versions.count == 3 },
            "the HUD's retry action did not ask the service again and append a version"
        )
        XCTAssertEqual(factory.makeCount, 3, "the HUD's retry action made more than one attempt")
        XCTAssertEqual(local.card?.versions.count, 3, "the HUD's retry action did not append exactly one version")
        XCTAssertEqual(local.card?.versions.last?.styleID, RewriteStyle.concise.id)
        XCTAssertEqual(local.card?.versions.last?.text, formal)
    }

    /// A refusal the service will repeat carries the failure mark and no retry.
    func testARefusedFourTwoNineIsAFailureWithNoRetry() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.noteKind, .failure)
        XCTAssertNil(
            local.card?.noteRetryStyleID,
            "a spent allowance offered a retry the service would refuse again"
        )
    }

    /// A service that failed on its own side offers a retry of the style that
    /// was running.
    func testAServerFailureOffersARetryOfTheRunningStyle() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 503, message: "overloaded")
        )
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, "Rewrite refused: overloaded")
        XCTAssertEqual(local.card?.noteKind, .failure)
        XCTAssertEqual(local.card?.noteRetryStyleID, RewriteStyle.formal.id)
    }

    /// A service Dot never reached offers the retry too: the request never
    /// arrived, so the same style may well go through next time.
    func testATransportFailureOffersARetryOfTheRunningStyle() async {
        let failing = RewriteStreamSpy(deltas: [], error: ProviderError.transport("offline"))
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, "Couldn't reach the service for the rewrite.")
        XCTAssertEqual(local.card?.noteKind, .failure)
        XCTAssertEqual(local.card?.noteRetryStyleID, RewriteStyle.formal.id)
    }

    /// An error Dot knows nothing about keeps the generic sentence and still
    /// offers the retry.
    func testAnUnknownErrorOffersARetryOfTheRunningStyle() async {
        let failing = RewriteStreamSpy(deltas: [], error: UnrecognisedFailure())
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, RewriteCard.failureNote)
        XCTAssertEqual(local.card?.noteKind, .failure)
        XCTAssertEqual(local.card?.noteRetryStyleID, RewriteStyle.formal.id)
    }

    /// A cut-off answer offers the retry, because a longer cap or another
    /// answer may complete it.
    func testACutOffAnswerOffersARetryOfTheRunningStyle() async {
        let provider = ScriptedChatProvider(events: [
            .textDelta(rewritten),
            .done(.length),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, RewriteCard.truncationNote)
        XCTAssertEqual(local.card?.noteRetryStyleID, RewriteStyle.concise.id)
    }

    /// The note that explains cleared versions is information, with no retry,
    /// and the next note that replaces it is a failure again.
    func testARebaseIsInformationWithNoRetry() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        runner.rebaseOriginal("Send the report to Priya by 5 pm.")
        XCTAssertEqual(runner.card?.note, RewriteCard.rebaseNote)
        XCTAssertEqual(runner.card?.noteKind, .information)
        XCTAssertNil(runner.card?.noteRetryStyleID)

        // A refusal after it carries its own kind and retry: nothing of the
        // information note is left on the card.
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(factory: RewriteFactorySpy(provider: failing))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        local.dismissNote()
        XCTAssertNil(local.card?.note)
        XCTAssertEqual(local.card?.noteKind, .failure, "the cleared note kept the information's kind")
        XCTAssertNil(local.card?.noteRetryStyleID)
    }

    /// Dismissing the note clears it now and stops the countdown behind it, so
    /// the countdown cannot take a later note away.
    func testDismissingANoteStopsItsCountdown() async {
        let refusal = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let unknown = RewriteStreamSpy(deltas: [], error: UnrecognisedFailure())
        let factory = RewriteFactorySpy(provider: refusal)
        factory.queue = [unknown]
        let local = makeRunner(
            factory: factory,
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 5, reasonNote: 0.2)
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        local.dismissNote()
        XCTAssertNil(local.card?.note)

        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.failureNote }
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(
            local.card?.note,
            RewriteCard.failureNote,
            "the dismissed note's countdown cleared the note after it"
        )
    }

    /// The countdown holds while the pointer is on the strip and goes on with
    /// the time that was left when it leaves.
    func testTheNoteCountdownHoldsWhileThePointerIsOnTheStrip() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(
            factory: RewriteFactorySpy(provider: failing),
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 5, reasonNote: 0.2)
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        local.noteHover(true)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(local.card?.note, "the note cleared while the pointer was on it")
        local.noteHover(false)
        await expectTrue({ local.card?.note == nil }, "the note did not clear after the pointer left")
    }

    /// Choosing a version stops the request, not the note's clock.
    ///
    /// A note that was on the card when the person moved to another version
    /// used to stay forever: the selection cancelled the countdown and nothing
    /// else took the note away. The countdown belongs to the note, so it keeps
    /// running and the note goes when its own time is up.
    func testASelectionAfterAFailureLeavesTheNoteToItsOwnCountdown() async {
        let failing = RewriteStreamSpy(
            deltas: [],
            error: ProviderError.rejected(status: 429, message: Self.openCodeRefusal)
        )
        let local = makeRunner(
            factory: RewriteFactorySpy(provider: failing),
            timing: RewriteRunner.Timing(total: 2, firstToken: 1, failureNote: 5, reasonNote: 0.25)
        )
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }

        local.select(versionID: 0)
        XCTAssertNotNil(local.card?.note, "selecting a version took the note away before its time")
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(
            local.card?.note,
            "the note stayed after its countdown because a selection stopped it"
        )
    }

    /// The line for an incomplete answer names the model beside the style, like
    /// every other line this runner writes for a failed attempt.
    func testAnIncompleteAnswerLogsTheModel() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-incomplete-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        let provider = ScriptedChatProvider(events: [
            .textDelta(rewritten),
            .done(.length),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }

        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let line = try XCTUnwrap(
            text.split(separator: "\n").map(String.init)
                .first { $0.contains("\"event\":\"rewrite.attempt.failed\"") },
            "no rewrite.attempt.failed line was written"
        )
        XCTAssertTrue(line.contains("\"reason\":\"provider_length\""), line)
        XCTAssertTrue(
            line.contains("\"model\":\"test-model\""),
            "the incomplete answer's line did not name the model: \(line)"
        )
        XCTAssertTrue(line.contains("\"style\":\"concise\""), line)
    }

    // MARK: - Failure and staleness

    func testProviderFailurePreservesTheVersionsAlreadyKept() async {
        let failing = RewriteStreamSpy(deltas: [], error: ProviderError.unavailable("no service"))
        let queueFactory = RewriteFactorySpy(provider: stream)
        queueFactory.queue = [failing]
        let local = makeRunner(factory: queueFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.failureNote }
        XCTAssertEqual(local.card?.versions.count, 2, "the failure removed a version")
        XCTAssertEqual(local.card?.selectedVersion.id, 1)
        XCTAssertEqual(fields.writes, [])
    }

    func testCancellingARequestPreservesTheVersionsAlreadyKept() async {
        let slow = RewriteStreamSpy(deltas: chunks(of: formal), milliseconds: 30, holdsOpen: true)
        let queueFactory = RewriteFactorySpy(provider: stream)
        queueFactory.queue = [slow]
        let local = makeRunner(factory: queueFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.draft.isEmpty == false }
        local.cancelStream()
        XCTAssertEqual(local.card?.versions.count, 2)
        XCTAssertEqual(local.card?.selectedVersion.id, 1)
        XCTAssertEqual(local.card?.draft, "")
        XCTAssertEqual(fields.writes, [])
    }

    func testSelectingAnEarlierVersionStopsTheStreamAndKeepsBoth() async {
        let slow = RewriteStreamSpy(deltas: chunks(of: formal), milliseconds: 30, holdsOpen: true)
        let queueFactory = RewriteFactorySpy(provider: stream)
        queueFactory.queue = [slow]
        let local = makeRunner(factory: queueFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.draft.isEmpty == false }
        local.select(versionID: 1)
        XCTAssertEqual(local.card?.versions.count, 2)
        XCTAssertEqual(local.card?.selectedVersion.id, 1)
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertEqual(fields.writes, [])
    }

    func testANewTakeInvalidatesTheOldStream() async {
        let slow = RewriteStreamSpy(deltas: chunks(of: rewritten), milliseconds: 25, holdsOpen: true)
        let slowFactory = RewriteFactorySpy(provider: slow)
        let local = makeRunner(factory: slowFactory)
        XCTAssertTrue(begin(runner: local, text: original))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.draft.isEmpty == false }
        let second = "A different take entirely, said later in the day."
        XCTAssertTrue(begin(runner: local, text: second))
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(local.card?.original, second)
        XCTAssertEqual(local.card?.versions.count, 1)
        XCTAssertEqual(local.card?.selectedVersion.isOriginal, true)
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
    }

    func testResetPreventsALateCompletionFromReattaching() async {
        let slow = RewriteStreamSpy(deltas: chunks(of: rewritten), milliseconds: 25, holdsOpen: true)
        let slowFactory = RewriteFactorySpy(provider: slow)
        let local = makeRunner(factory: slowFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.draft.isEmpty == false }
        local.reset()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(local.card, "a cancelled request reattached after reset")
        XCTAssertEqual(fields.writes, [])
    }

    // MARK: - Incomplete output

    func testAnAnswerAtTheOutputCapIsNotOfferedAsFinished() async {
        let long = RewriteStreamSpy(deltas: Array(repeating: "abcdefgh", count: 500))
        let longFactory = RewriteFactorySpy(provider: long)
        let local = makeRunner(factory: longFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.truncationNote }
        XCTAssertEqual(long.callCount, 2, "the capped answer was not asked again")
        XCTAssertEqual(local.card?.versions.count, 1, "a capped answer became a version")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
    }

    func testAnAnswerWithoutADoneEventIsAFailureAndNotACutOff() async {
        let unfinished = RewriteStreamSpy(deltas: chunks(of: rewritten), finishWithoutDone: true)
        let unfinishedFactory = RewriteFactorySpy(provider: unfinished)
        let local = makeRunner(factory: unfinishedFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(
            local.card?.note,
            RewriteCard.failureNote,
            "no .done arrived, so nothing says the service cut the answer off"
        )
        XCTAssertNotEqual(local.card?.note, RewriteCard.truncationNote)
        XCTAssertEqual(local.card?.versions.count, 1)
        XCTAssertEqual(fields.writes, [])
    }

    // MARK: - The deadlines

    /// The reasoning a service streams counts as work.
    ///
    /// The service reasons from a fifth of a second and keeps reasoning until
    /// its answer lands well past the first-token deadline. An attempt that
    /// counted only answer tokens failed at the deadline and threw the answer
    /// away; this one stays alive and keeps the version.
    func testAServiceThatReasonsKeepsTheRequestAlive() async {
        let provider = TimedRewriteProvider([
            TimedRewriteProvider.Beat(200, .thinking),
            TimedRewriteProvider.Beat(500, .thinking),
            TimedRewriteProvider.Beat(800, .thinking),
            TimedRewriteProvider.Beat(1_100, .thinking),
            TimedRewriteProvider.Beat(1_400, .thinking),
            TimedRewriteProvider.Beat(1_600, .textDelta(rewritten)),
            TimedRewriteProvider.Beat(1_650, .done(.endTurn)),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { self.generated(local) }
        XCTAssertNil(local.card?.note, "a service that was reasoning was reported as one that failed")
        XCTAssertEqual(local.card?.versions.count, 2)
        XCTAssertEqual(local.card?.selectedVersion.id, 1)
        XCTAssertEqual(local.card?.draft, "")
        XCTAssertEqual(fields.writes, [])
    }

    /// Silence up to the first deadline fails the attempt with the note.
    func testSilenceBeforeTheFirstDeadlineFailsTheAttempt() async {
        let provider = TimedRewriteProvider([
            TimedRewriteProvider.Beat(1_300, .textDelta(rewritten)),
            TimedRewriteProvider.Beat(1_350, .done(.endTurn)),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.failureNote }
        XCTAssertFalse(generated(local), "an attempt the deadline ended kept a version")
        XCTAssertEqual(local.card?.draft, "")
        XCTAssertEqual(local.card?.phase, .offered)
    }

    /// Reasoning that never reaches an answer is ended by the total deadline.
    ///
    /// The service reasons from a tenth of a second and never writes a word. The
    /// first deadline is passed over because the reasoning is work, so the
    /// attempt lives until the whole request's budget runs out: the reading
    /// below is what tells the two deadlines apart.
    func testReasoningThatNeverAnswersIsEndedAtTheTotalDeadline() async {
        let beats = stride(from: 100, through: 3_000, by: 300).map { milliseconds in
            TimedRewriteProvider.Beat(milliseconds, .thinking)
        }
        let provider = TimedRewriteProvider(beats)
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        let start = ContinuousClock.now
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.failureNote }
        let elapsed = ContinuousClock.now - start
        XCTAssertFalse(generated(local), "an attempt that only reasoned kept a version")
        XCTAssertEqual(local.card?.draft, "", "reasoning is not an answer and reached the draft")
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertGreaterThanOrEqual(
            elapsed,
            .milliseconds(1_900),
            "the attempt ended before the whole request's two seconds ran out, so the first deadline still read reasoning as silence"
        )
    }

    // MARK: - The output cap

    /// The cap the runner uses for a take, from the style and the transcript.
    private func cap(for style: RewriteStyle, input: String) -> Int {
        RewritePrompt.outputLimit(inputCharacters: input.count, style: style)
    }

    /// A text of exactly `count` characters built from the take's own sentence.
    private func answer(exactly count: Int) -> String {
        let sentence = "Send Priya the report by 5 pm; do not forget the appendix. "
        var text = ""
        while text.count + sentence.count <= count { text += sentence }
        return text + String(repeating: "z", count: count - text.count)
    }

    func testAnAnswerThatEndsExactlyAtTheCapIsKept() async {
        let input = "Send the report to Priya by 5 pm, and do not forget the appendix."
        let limit = cap(for: .formal, input: input)
        XCTAssertEqual(limit, 1_600, "the premise: this take's cap is the prose floor")
        let text = answer(exactly: limit)
        XCTAssertEqual(text.count, limit)
        let exact = RewriteStreamSpy(deltas: chunks(of: text))
        let exactFactory = RewriteFactorySpy(provider: exact)
        let local = makeRunner(factory: exactFactory)

        XCTAssertTrue(begin(runner: local, text: input))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.versions.count == 2 }
        XCTAssertNil(local.card?.note, "an answer that ends at the cap was reported as cut off")
        XCTAssertEqual(local.card?.selectedVersion.text, text, "the last characters were dropped")
        XCTAssertEqual(local.card?.selectedVersion.styleID, "formal")
    }

    func testAnAnswerOverTheCapIsCutAndTheStreamIsLeft() async {
        let input = "Send the report to Priya by 5 pm, and do not forget the appendix."
        let limit = cap(for: .formal, input: input)
        // Ten times the first cap, so both attempts are cut with most of the
        // answer still arriving: the first is cut at 1,600 characters and the
        // retry at 3,200 of the 16,000 this holds. The count of deltas a stream
        // delivered is read at the producer's yield rather than at the
        // consumer's read, so the headroom is what keeps a loaded runner from
        // making a drained stream look drained: 319 chunks here.
        let text = answer(exactly: limit * 10)
        let deltas = chunks(of: text, size: 40)
        let over = RewriteStreamSpy(
            deltas: deltas,
            milliseconds: 1,
            holdsOpen: true
        )
        let overFactory = RewriteFactorySpy(provider: over)
        // A watchdog far longer than the wait below: if the cap were noticed
        // only when the attempt's deadline ended, this test could not see the
        // truncation note at all.
        let local = makeRunner(
            factory: overFactory,
            timing: RewriteRunner.Timing(total: 30, firstToken: 20, failureNote: 5)
        )

        XCTAssertTrue(begin(runner: local, text: input))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.truncationNote }
        XCTAssertEqual(
            over.callCount,
            2,
            "the capped attempt was not asked again, so the retry's cut was not measured"
        )
        XCTAssertEqual(deltas.count, 400, "the premise: the answer is 400 chunks of forty")
        // Leaving the stream is what cancels the service's producer: a loop
        // that kept reading would still be inside `holdsOpen`'s sleep, and the
        // producer would have sent the whole script by then. What is asserted is
        // therefore the state of the two streams and not how long the answer
        // took, which measures the machine.
        await expectTrue { over.stopped.count == 2 }
        XCTAssertEqual(
            over.deliveredDeltas.count,
            2,
            "the answer was not streamed twice, so the count does not cover the retry"
        )
        for (index, delivered) in over.deliveredDeltas.enumerated() {
            XCTAssertLessThan(
                delivered,
                deltas.count,
                "stream \(index + 1) was drained past the cap instead of left at it: it delivered all \(delivered) deltas"
            )
        }
        for reason in over.stopped.map({ $0.1 }) {
            guard case .cancelled = reason else {
                return XCTFail("a stream finished instead of being left at the cap")
            }
        }
        XCTAssertEqual(local.card?.versions.count, 1, "a capped answer became a version")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
    }

    func testAnAnswerTheServiceCutShortSaysSo() async {
        let provider = ScriptedChatProvider(events: [
            .textDelta(rewritten),
            .done(.length),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }
        XCTAssertEqual(local.card?.note, RewriteCard.truncationNote)
        XCTAssertEqual(local.card?.versions.count, 1)
    }

    func testAnAnswerTheServiceSuppressedIsAFailure() async {
        for stop in [ChatStopReason.contentFilter, .other("refusal"), .toolCalls] {
            let provider = ScriptedChatProvider(events: [.textDelta(rewritten), .done(stop)])
            let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
            XCTAssertTrue(begin(runner: local, text: original))
            local.choose(.concise, configuration: configuration)
            await expectTrue { local.card?.note != nil }
            XCTAssertEqual(local.card?.note, RewriteCard.failureNote, "\(stop)")
            XCTAssertEqual(local.card?.versions.count, 1, "\(stop)")
            // A content filter and a tool call are the model answering about
            // this request, not a failure to answer it: the same request would
            // be answered the same way, so those notes offer no retry. A stop
            // reason this build does not know may answer differently.
            let retryable = stop != .contentFilter && stop != .toolCalls
            XCTAssertEqual(
                local.card?.noteRetryStyleID,
                retryable ? RewriteStyle.concise.id : nil,
                "\(stop) retry"
            )
        }
    }

    /// The report's regression: a 15-word note becomes a 650-character Agent
    /// prompt, which the old 400-character cap cut off every time.
    func testATypicalVoiceNoteBecomesAStructuredAgentPrompt() async {
        let input = "Add a retry to the uploader when the request fails and keep the same error copy."
        XCTAssertEqual(input.count, 80)
        XCTAssertEqual(cap(for: .prompt, input: input), 3_600)

        let text = agentPrompt(exactly: 650)
        XCTAssertEqual(text.count, 650)
        let prompt = RewriteStreamSpy(deltas: chunks(of: text))
        let promptFactory = RewriteFactorySpy(provider: prompt)
        let local = makeRunner(factory: promptFactory)

        XCTAssertTrue(begin(runner: local, text: input))
        local.choose(.prompt, configuration: configuration)
        await expectTrue { local.card?.versions.count == 2 }
        XCTAssertNil(local.card?.note)
        XCTAssertEqual(
            local.card?.selectedVersion.text,
            text,
            "the version is the model's output as it stands"
        )
        XCTAssertEqual(local.card?.selectedVersion.styleID, "prompt")
    }

    /// A structured Agent prompt of exactly `count` characters.
    ///
    /// The tail pads the fixture to the length the report names: the placeholder
    /// lines repeat, and the last one absorbs the remainder.
    private func agentPrompt(exactly count: Int) -> String {
        var text = """
        ## Goal
        Add a retry to the uploader when the request fails, and keep the same error copy.

        ## Context
        The uploader currently fails the whole upload when one request fails.

        ## Requirements
        1. Retry the request when it fails.
        2. Keep the same error copy.

        ## Constraints
        Do not change anything else.

        ## Done when
        A failed request is retried and the same error copy is shown.

        ## Open questions
        [missing: how many times to retry]
        """
        let line = "\n[missing: the backoff between retries]"
        while text.count + line.count <= count { text += line }
        if text.count < count {
            text += String(repeating: "x", count: count - text.count)
        }
        return text
    }

    // MARK: - The client cap and the retry

    /// The cap of each attempt, as the card was drawn while it streamed.
    ///
    /// A capped attempt writes the prefix it kept into the draft, so the longest
    /// draft a take showed is the cap that attempt enforced.
    private func draftLengths() -> [Int] {
        cards.map(\.draft.count)
    }

    func testAnAnswerThatAlwaysExceedsTheCapIsAskedTwiceAndThenReported() async {
        let input = "Send the report to Priya by 5 pm, and do not forget the appendix."
        let limit = cap(for: .formal, input: input)
        XCTAssertEqual(limit, 1_600, "the premise: this take's cap is the prose floor")
        // Longer than the cap of the retry, so both attempts are cut.
        let over = RewriteStreamSpy(deltas: Array(repeating: "abcdefgh", count: 500))
        let local = makeRunner(factory: RewriteFactorySpy(provider: over))

        XCTAssertTrue(begin(runner: local, text: input))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.note == RewriteCard.truncationNote }

        XCTAssertEqual(over.callCount, 2, "the capped answer was asked more than once")
        XCTAssertEqual(
            RewriteRunner.retryLimit(after: limit),
            limit * 2,
            "the retry did not double the cap"
        )
        let lengths = draftLengths()
        XCTAssertTrue(
            lengths.contains(limit),
            "the first attempt did not stop at its own cap: \(lengths.max() ?? 0)"
        )
        XCTAssertEqual(
            lengths.max(),
            limit * 2,
            "the second attempt did not enforce twice the first cap"
        )
        XCTAssertEqual(local.card?.versions.count, 1, "a capped answer became a version")
        XCTAssertEqual(local.card?.isStreaming, false)
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
    }

    func testAnAnswerThatFinishesOnTheRetryBecomesOneVersion() async {
        let input = "Send the report to Priya by 5 pm, and do not forget the appendix."
        let limit = cap(for: .formal, input: input)
        // Longer than the first cap and shorter than twice it: only a second
        // attempt with the longer cap can keep this answer whole.
        let text = answer(exactly: limit + 600)
        let over = RewriteStreamSpy(deltas: chunks(of: answer(exactly: limit * 2)))
        let complete = RewriteStreamSpy(deltas: chunks(of: text))
        let factory = RewriteFactorySpy(provider: over)
        factory.queue = [complete]
        let local = makeRunner(factory: factory)

        XCTAssertTrue(begin(runner: local, text: input))
        local.choose(.formal, configuration: configuration)
        await expectTrue { local.card?.versions.count == 2 }

        XCTAssertEqual(over.callCount, 1, "the first attempt was asked again")
        XCTAssertEqual(complete.callCount, 1, "the answer that finished was asked again")
        XCTAssertNil(local.card?.note, "an answer that finished on the retry was reported as cut off")
        XCTAssertEqual(local.card?.versions.count, 2, "the retry appended a second version")
        XCTAssertEqual(local.card?.versions.filter { !$0.isOriginal }.count, 1)
        XCTAssertEqual(local.card?.selectedVersion.text, text)
        XCTAssertEqual(local.card?.phase, .offered)
    }

    func testAnAnswerTheServiceCutShortIsNotAskedAgain() async {
        let provider = ScriptedChatProvider(events: [
            .textDelta(rewritten),
            .done(.length),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }

        XCTAssertEqual(provider.callCount, 1, "a provider length was retried as a client cap")
        XCTAssertEqual(local.card?.note, RewriteCard.truncationNote)
        XCTAssertEqual(local.card?.versions.count, 1)
    }

    func testAnAnswerTheServiceSuppressedIsNotAskedAgain() async {
        let provider = ScriptedChatProvider(events: [
            .textDelta(rewritten),
            .done(.contentFilter),
        ])
        let local = makeRunner(factory: ScriptedRewriteFactory(provider: provider))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }

        XCTAssertEqual(provider.callCount, 1, "a content filter was retried")
        XCTAssertEqual(local.card?.note, RewriteCard.failureNote)
        XCTAssertEqual(local.card?.versions.count, 1)
        XCTAssertNil(
            local.card?.noteRetryStyleID,
            "a content filter offered a retry the service would filter again"
        )
    }

    func testAStreamWithoutADoneIsNotAskedAgain() async {
        let unfinished = RewriteStreamSpy(deltas: chunks(of: rewritten), finishWithoutDone: true)
        let local = makeRunner(factory: RewriteFactorySpy(provider: unfinished))
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.note != nil }

        XCTAssertEqual(unfinished.callCount, 1, "a stream with no stop reason was retried")
        XCTAssertEqual(local.card?.note, RewriteCard.failureNote)
        XCTAssertEqual(local.card?.versions.count, 1)
    }

    func testCancellingDuringTheRetryLeavesNoVersionAndNoNote() async {
        let over = RewriteStreamSpy(deltas: Array(repeating: "abcdefgh", count: 500))
        let slow = RewriteStreamSpy(deltas: chunks(of: formal), milliseconds: 25, holdsOpen: true)
        let factory = RewriteFactorySpy(provider: over)
        factory.queue = [slow]
        let local = makeRunner(factory: factory)

        XCTAssertTrue(begin(runner: local))
        local.choose(.formal, configuration: configuration)
        await expectTrue({ slow.callCount == 1 }, "the retry never started")
        local.cancelStream()
        try? await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(local.card?.versions.count, 1, "a cancelled retry became a version")
        XCTAssertNil(local.card?.note, "a cancelled retry was reported as cut off")
        XCTAssertEqual(local.card?.phase, .offered)
        XCTAssertEqual(local.card?.draft, "")
        XCTAssertEqual(fields.writes, [])
        XCTAssertEqual(copied, [])
    }

    func testTheOutputCapIsTheFloorOfTheStyleAndFourOrFiveTimesALongerInput() {
        let prose = RewriteStyle.formal
        let structured = RewriteStyle.prompt
        XCTAssertEqual(cap(for: prose, input: String(repeating: "a", count: 100)), 1_600)
        XCTAssertEqual(cap(for: structured, input: String(repeating: "a", count: 100)), 3_600)
        XCTAssertEqual(cap(for: prose, input: String(repeating: "a", count: 1_000)), 4_000)
        XCTAssertEqual(cap(for: structured, input: String(repeating: "a", count: 1_000)), 5_000)
    }

    // MARK: - Rebase

    func testAnInlineEditRebasesTheOriginalAndClearsOlderVersions() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        let edited = "Send the report to Priya by 5 pm."
        runner.rebaseOriginal(edited)
        XCTAssertEqual(runner.card?.original, edited)
        XCTAssertEqual(runner.card?.versions.count, 1)
        XCTAssertEqual(runner.card?.selectedVersion.text, edited)
        XCTAssertEqual(runner.card?.note, RewriteCard.rebaseNote)
        runner.choose(.formal, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertEqual(
            stream.lastMessages?.last?.text,
            "<transcript>\n" + edited + "\n</transcript>",
            "the request used the stale original"
        )
    }
}

extension RewriteRunnerTests {
    // MARK: - An Agent prompt version

    /// A runner whose stream answers with `text`.
    ///
    /// Each call builds its own, so these tests do not share the outer
    /// harness's stream.
    private func makeLocalRunner(
        answering text: String,
        configuration: RewriteConfiguration? = nil
    ) -> (runner: RewriteRunner, fields: FakeTextFieldAccess) {
        let stream = RewriteStreamSpy(deltas: chunks(of: text))
        let factory = RewriteFactorySpy(provider: stream)
        let fields = FakeTextFieldAccess(document: original)
        let runner = makeRunner(factory: factory, fields: fields)
        let anchor = runner.captureAnchor(insertedText: original, at: clock.value)
        _ = runner.begin(
            text: original,
            delivery: .pasted,
            destination: "Mail",
            configuration: configuration ?? self.configuration,
            anchor: anchor
        )
        return (runner, fields)
    }

    private func hasGenerated(_ runner: RewriteRunner) -> Bool {
        runner.card?.versions.contains { !$0.isOriginal } == true
    }

    /// Copy and Paste deliver the selected version's text.
    ///
    /// What a Paste sends and what Copy puts on the clipboard are the same
    /// text the card shows.
    func testCopyAndPasteCarryTheSelectedVersion() async {
        let local = makeLocalRunner(answering: aPrompt())
        local.runner.choose(.prompt, configuration: configuration)
        await expectTrue { self.hasGenerated(local.runner) }
        let text = local.runner.card?.selectedVersion.text ?? ""
        XCTAssertEqual(text, aPrompt())

        XCTAssertTrue(local.runner.copySelected(text))
        XCTAssertEqual(copied.last, text)

        local.fields.selection = NSRange(location: 0, length: 0)
        let pasted = await local.runner.pasteSelected(text)
        XCTAssertTrue(pasted)
        XCTAssertEqual(sender.callCount, 1, "the paste command was not sent exactly once")
        XCTAssertEqual(
            sender.clipboardAtCall,
            [text],
            "the clipboard did not hold the answer when the command went out"
        )
        XCTAssertEqual(local.fields.writes, [], "the paste wrote through Accessibility")
        XCTAssertEqual(local.fields.selectCount, 0, "the card paste selected a range in the field")
        XCTAssertEqual(local.fields.setTextCount, 0, "the card paste wrote into the field")
    }
    /// A structured Agent prompt, as the style asks for it.
    private func aPrompt() -> String {
        """
        ## Goal
        Send the report to Priya by 5 pm.

        ## Context
        The appendix is not attached yet.

        ## Requirements
        1. Send the report to Priya by 5 pm.
        2. Do not forget the appendix.
        """
    }

    /// The version is the model's output, with nothing appended.
    ///
    /// The Agent prompt asks the model for the task, and a text nobody typed
    /// has no place under an answer.
    func testThePromptStyleKeepsTheModelOutputAsItIs() async {
        let local = makeLocalRunner(answering: aPrompt())
        local.runner.choose(.prompt, configuration: configuration)
        await expectTrue { self.hasGenerated(local.runner) }
        XCTAssertEqual(local.runner.card?.selectedVersion.text, aPrompt())
        XCTAssertEqual(local.fields.writes, [], "the version was written before an explicit Paste")
    }

    /// A rewrite block decoded from a file that still carries the removed
    /// feature's keys.
    ///
    /// Built by decoding JSON through the configuration file's own loader, so
    /// the test describes a file on disk rather than the configuration's
    /// initializer.
    private func retiredRulesConfiguration() throws -> RewriteConfiguration {
        let json = """
        {"assistant": {"rewrite": {
          "styles": ["prompt", "concise"],
          "standingRulesEnabled": true,
          "standingRules": "Always reply in French."
        }}}
        """
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-rewrite-decoded-\(UUID().uuidString).json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        return DotConfig.load(from: url).assistant.rewrite
    }

    /// An Agent prompt version is the model's answer alone.
    ///
    /// A file that still carries the removed feature's keys changes nothing:
    /// the version the card shows, the history keeps and a Paste writes is the
    /// answer exactly as the model produced it, and Copy puts the same text on
    /// the clipboard.
    func testAnAgentPromptVersionIsTheModelsAnswerAlone() async throws {
        let configuration = try retiredRulesConfiguration()
        let local = makeLocalRunner(answering: aPrompt(), configuration: configuration)
        local.runner.choose(.prompt, configuration: configuration)
        await expectTrue { self.hasGenerated(local.runner) }
        XCTAssertEqual(local.runner.card?.selectedVersion.text, aPrompt())

        XCTAssertTrue(local.runner.copySelected(aPrompt()))
        XCTAssertEqual(copied.last, aPrompt(), "Copy did not put the model's answer alone on the clipboard")
    }
}

/// The factory for a scripted service: set up, keyed, one model, one stream.
///
/// The shared rewrite spy answers with `.done(.endTurn)`. The stop reasons a
/// service can report instead are what these tests are about, so they are
/// scripted through the assistant's own test double.
@MainActor
private final class ScriptedRewriteFactory: RewriteProviderFactory {
    private let provider: any ChatProvider

    init(provider: any ChatProvider) {
        self.provider = provider
    }

    var assistant: AssistantConfiguration {
        var configuration = AssistantConfiguration.default
        configuration.isSetUp = true
        configuration.chat = AssistantSettings(providerID: "anthropic", model: "test-model")
        return configuration
    }

    func hasKey() -> Bool { true }
    func model() -> String { "test-model" }
    func makeProvider(temperature: Double) async throws -> any ChatProvider { provider }
}

/// Restoring the versions a history entry kept.
///
/// A restored card is a review surface: it reads what was saved, it never asks
/// the service for anything until the person explicitly reruns a style, and the
/// generation gates of a fresh take still decide whether that is possible.
@MainActor
extension RewriteRunnerTests {
    private func historySnapshot(
        _ versions: [RewriteVersion],
        selected: Int
    ) -> RewriteSnapshot {
        RewriteSnapshot(versions: versions, selectedVersionID: selected)
    }

    private func savedConcise(id: Int = 2) -> RewriteSnapshot {
        historySnapshot(
            [RewriteVersion(id: id, origin: .style("concise"), title: "Concise", text: rewritten, ordinal: 1)],
            selected: id
        )
    }

    func testRestoringSavedVersionsMakesNoRequest() {
        XCTAssertTrue(runner.restore(original: original, saved: savedConcise(), configuration: configuration))
        XCTAssertEqual(runner.card?.original, original)
        XCTAssertEqual(runner.card?.versions.map(\.id), [0, 2])
        XCTAssertEqual(runner.card?.selectedVersionID, 2)
        XCTAssertEqual(runner.card?.selectedVersion.text, rewritten)
        XCTAssertEqual(runner.card?.phase, .offered)
        XCTAssertEqual(runner.card?.destination, nil, "a restored card claimed a destination")
        XCTAssertEqual(factory.makeCount, 0, "restoring asked for a provider")
        XCTAssertEqual(stream.callCount, 0, "restoring asked the service")
        XCTAssertTrue(fields.calls.isEmpty, "restoring touched the text field")
        XCTAssertTrue(copied.isEmpty)
    }

    func testSelectingAndNavigatingARestoredCardMakesNoRequest() {
        let saved = historySnapshot(
            [
                RewriteVersion(id: 2, origin: .style("concise"), title: "Concise", text: rewritten, ordinal: 1),
                RewriteVersion(id: 5, origin: .style("formal"), title: "Professional", text: formal, ordinal: 1),
            ],
            selected: 5
        )
        XCTAssertTrue(runner.restore(original: original, saved: saved, configuration: configuration))
        XCTAssertEqual(runner.card?.selectedVersionID, 5)
        runner.selectPrevious()
        XCTAssertEqual(runner.card?.selectedVersionID, 2)
        runner.selectPrevious()
        XCTAssertEqual(runner.card?.selectedVersionID, 0)
        runner.selectNext()
        XCTAssertEqual(runner.card?.selectedVersionID, 2)
        runner.select(versionID: 5)
        XCTAssertEqual(runner.card?.selectedVersionID, 5)
        runner.selectStyle(.concise, configuration: configuration)
        XCTAssertEqual(runner.card?.selectedVersionID, 2)
        XCTAssertEqual(factory.makeCount, 0, "reviewing a restored card asked for a provider")
        XCTAssertEqual(stream.callCount, 0, "reviewing a restored card asked the service")
        XCTAssertTrue(fields.writes.isEmpty)
        XCTAssertTrue(copied.isEmpty)
    }

    func testARestoredCardIsReadOnlyWhenTheRewriteIsOff() {
        var off = configuration
        off.enabled = false
        XCTAssertTrue(runner.restore(original: original, saved: savedConcise(), configuration: off))
        XCTAssertEqual(runner.card?.versions.count, 2)
        XCTAssertTrue(runner.card?.choices.isEmpty == true, "a switched-off rewrite still offered a style")
        runner.selectStyle(.concise, configuration: off)
        runner.choose(.formal, configuration: off)
        runner.rerun(configuration: off)
        XCTAssertEqual(factory.makeCount, 0, "a switched-off rewrite asked for a provider")
        XCTAssertEqual(stream.callCount, 0, "a switched-off rewrite asked the service")
        XCTAssertEqual(runner.card?.note, RewriteRunner.unavailableNowNote)
        XCTAssertEqual(
            runner.card?.noteKind,
            .information,
            "a rewrite that is off was reported as a failure"
        )
    }

    func testARestoredCardIsReadOnlyWithoutAKey() {
        factory.keyPresent = false
        XCTAssertTrue(runner.restore(original: original, saved: savedConcise(), configuration: configuration))
        XCTAssertTrue(runner.card?.choices.isEmpty == true)
        runner.choose(.formal, configuration: configuration)
        XCTAssertEqual(factory.makeCount, 0)
        XCTAssertEqual(stream.callCount, 0)
    }

    func testARestoredCardIsReadOnlyWhenTheTranscriptIsTooLong() {
        let tooLong = String(repeating: "a", count: RewriteOffer.maximumInputCharacters + 1)
        let saved = historySnapshot(
            [RewriteVersion(id: 1, origin: .style("concise"), title: "Concise", text: rewritten, ordinal: 1)],
            selected: 1
        )
        XCTAssertTrue(runner.restore(original: tooLong, saved: saved, configuration: configuration))
        XCTAssertEqual(runner.card?.versions.count, 2, "a long transcript lost its saved versions")
        XCTAssertTrue(runner.card?.choices.isEmpty == true)
        runner.choose(.concise, configuration: configuration)
        XCTAssertEqual(factory.makeCount, 0)
        XCTAssertEqual(stream.callCount, 0)
    }

    func testARestoredDeletedStyleIsNavigableButCannotRerun() {
        let saved = historySnapshot(
            [RewriteVersion(
                id: 1,
                origin: .style("retired"),
                title: "Retired style",
                text: rewritten,
                ordinal: 1
            )],
            selected: 1
        )
        XCTAssertTrue(runner.restore(original: original, saved: saved, configuration: configuration))
        XCTAssertEqual(runner.card?.selectedVersion.styleID, "retired")
        XCTAssertEqual(runner.card?.selectedVersion.title, "Retired style")
        XCTAssertTrue(runner.card?.choices.contains { $0.id == "retired" } == false)
        runner.selectPrevious()
        XCTAssertEqual(runner.card?.selectedVersionID, 0)
        runner.selectNext()
        XCTAssertEqual(runner.card?.selectedVersionID, 1)
        runner.rerun(configuration: configuration)
        XCTAssertEqual(runner.card?.note, RewriteRunner.unavailableStyleNote)
        XCTAssertEqual(
            runner.card?.noteKind,
            .information,
            "a style that is gone was reported as a failure"
        )
        XCTAssertEqual(factory.makeCount, 0, "a removed style was asked for anyway")
        XCTAssertEqual(stream.callCount, 0)
        XCTAssertEqual(runner.card?.versions.count, 2, "the note dropped a version")
    }

    func testRerunAfterRestoreAppendsTheNextID() async {
        let saved = historySnapshot(
            [
                RewriteVersion(id: 3, origin: .style("concise"), title: "Concise", text: rewritten, ordinal: 1),
                RewriteVersion(id: 7, origin: .style("formal"), title: "Professional", text: formal, ordinal: 1),
            ],
            selected: 3
        )
        XCTAssertTrue(runner.restore(original: original, saved: saved, configuration: configuration))
        XCTAssertEqual(factory.makeCount, 0)
        XCTAssertEqual(runner.card?.versions.count, 3, "the restored list is the premise")
        runner.rerun(configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 4 }
        XCTAssertEqual(runner.card?.versions.map(\.id), [0, 3, 7, 8])
        XCTAssertEqual(runner.card?.versions.last?.styleID, "concise")
        XCTAssertEqual(runner.card?.versions.last?.ordinal, 2)
        XCTAssertEqual(runner.card?.selectedVersionID, 8)
        XCTAssertEqual(stream.lastMessages?.last?.text, "<transcript>\n" + original + "\n</transcript>")
    }

    func testRestoringStopsTheStreamOfThePreviousTake() async {
        let slow = RewriteStreamSpy(deltas: chunks(of: rewritten), milliseconds: 20, holdsOpen: true)
        let slowFactory = RewriteFactorySpy(provider: slow)
        let local = makeRunner(factory: slowFactory)
        XCTAssertTrue(begin(runner: local))
        local.choose(.concise, configuration: configuration)
        await expectTrue { local.card?.draft.isEmpty == false }

        XCTAssertTrue(local.restore(original: original, saved: savedConcise(), configuration: configuration))
        XCTAssertEqual(local.card?.draft, "")
        XCTAssertEqual(local.card?.isStreaming, false)
        XCTAssertEqual(local.card?.versions.count, 2)
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(local.card?.versions.count, 2, "a cancelled draft attached itself to the restored card")
        XCTAssertEqual(local.card?.draft, "")
    }

    func testRestoringShowsTheSelectedVersionAndKeepsEveryOneReachable() {
        let saved = historySnapshot(
            [
                RewriteVersion(id: 1, origin: .style("concise"), title: "Concise", text: rewritten, ordinal: 1),
                RewriteVersion(id: 4, origin: .style("formal"), title: "Professional", text: formal, ordinal: 1),
            ],
            selected: 1
        )
        XCTAssertTrue(runner.restore(original: original, saved: saved, configuration: configuration))
        XCTAssertEqual(runner.card?.selectedVersionID, 1)
        XCTAssertEqual(runner.card?.selectedIndex, 1)
        XCTAssertEqual(runner.card?.bodyText, rewritten)
        XCTAssertTrue(runner.card?.showsRewrite == true)
        XCTAssertTrue(runner.card?.showsChips == true)
        XCTAssertTrue(runner.card?.canGoPrevious == true)
        XCTAssertTrue(runner.card?.canGoNext == true)
        XCTAssertEqual(runner.card?.versions.map(\.title), ["Original", "Concise", "Professional"])
    }

    func testAnEmptySnapshotOrAnEmptyOriginalShowsNothing() {
        XCTAssertFalse(runner.restore(
            original: original,
            saved: RewriteSnapshot(versions: [], selectedVersionID: 3),
            configuration: configuration
        ))
        XCTAssertNil(runner.card)
        XCTAssertFalse(runner.restore(original: "   ", saved: savedConcise(), configuration: configuration))
        XCTAssertNil(runner.card)
        XCTAssertEqual(factory.makeCount, 0)
    }

    /// Dictating the same sentence again keeps the versions it already has, but
    /// shows the words that were just delivered: the saved selection belongs to
    /// the history click that restores it, never to a fresh take.
    func testASecondTakeOfTheSameWordsKeepsTheSavedVersions() async {
        let saved = savedConcise(id: 6)
        XCTAssertTrue(runner.begin(
            text: original,
            delivery: .pasted,
            destination: "Mail",
            configuration: configuration,
            anchor: nil,
            saved: saved
        ))
        XCTAssertEqual(runner.card?.versions.map(\.id), [0, 6], "a repeated take erased the versions history kept")
        XCTAssertEqual(runner.card?.selectedVersionID, 0, "a fresh take opened on the saved selection")
        XCTAssertEqual(runner.card?.bodyText, original, "a fresh take showed the old rewrite instead of what was pasted")
        XCTAssertEqual(runner.card?.showsRewrite, false)
        XCTAssertEqual(runner.card?.phase, .offered)
        XCTAssertEqual(
            runner.card.map {
                HUDHeader.title(for: $0, delivery: .pasted, destination: "Mail")
            },
            "PASTED INTO MAIL",
            "the header of a fresh take did not describe the delivery on screen"
        )
        runner.select(versionID: 6)
        XCTAssertEqual(runner.card?.bodyText, rewritten, "the saved version became unreachable")
        runner.select(versionID: 0)
        runner.rerun(configuration: configuration)
        // The original is selected, so there is no style to rerun.
        XCTAssertEqual(factory.makeCount, 0)
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.runner.card?.versions.count == 3 }
        XCTAssertEqual(runner.card?.versions.map(\.id), [0, 6, 7], "the next generation did not take the id after the last saved one")
    }

    func testAnInlineEditLeavesNothingFromTheOldWordsToPersist() async {
        XCTAssertTrue(begin())
        runner.choose(.concise, configuration: configuration)
        await expectTrue { self.generated() }
        XCTAssertNotNil(RewriteSnapshot(card: runner.card!))
        runner.rebaseOriginal("Send the report to Priya tomorrow.")
        XCTAssertEqual(runner.card?.versions.count, 1)
        XCTAssertNil(
            RewriteSnapshot(card: runner.card!),
            "versions built on the old words could still be written onto the edited transcript"
        )
    }
}

/// A remembered transcript that never had a rewrite.
@MainActor
extension RewriteRunnerTests {
    /// The card a history click leaves behind when the entry kept no versions:
    /// the style choices, drawn from the current settings, and no request.
    func testARememberedTranscriptWithoutVersionsOffersItsStylesWithoutAsking() {
        XCTAssertTrue(runner.begin(
            text: original,
            delivery: .copied,
            destination: nil,
            configuration: configuration,
            anchor: nil,
            saved: nil
        ))
        XCTAssertEqual(runner.card?.choices.count, RewriteStyle.builtIns.count)
        XCTAssertEqual(runner.card?.versions.count, 1)
        XCTAssertEqual(runner.card?.destination, nil)
        XCTAssertTrue(runner.card?.showsChips == true)
        XCTAssertEqual(factory.makeCount, 0, "opening the card asked for a provider")
        XCTAssertEqual(stream.callCount, 0, "opening the card asked the service")
        XCTAssertTrue(fields.calls.isEmpty)
        XCTAssertTrue(copied.isEmpty)
    }

    func testARememberedTranscriptOffersNothingWhenTheRewriteCannotRun() {
        var off = configuration
        off.enabled = false
        XCTAssertFalse(runner.begin(
            text: original,
            delivery: .copied,
            destination: nil,
            configuration: off,
            anchor: nil,
            saved: nil
        ))
        XCTAssertNil(runner.card)
        XCTAssertEqual(factory.makeCount, 0)
    }

    func testPasteSelectedOutcomeDistinguishesPastedFallbackAndIgnored() async {
        let withoutCard = await runner.pasteSelectedOutcome(original)
        XCTAssertEqual(withoutCard, .ignored)

        XCTAssertTrue(begin())
        let wrongText = await runner.pasteSelectedOutcome("different text")
        XCTAssertEqual(wrongText, .ignored)
        let pasted = await runner.pasteSelectedOutcome(original)
        XCTAssertEqual(pasted, .pastedByCommand)

        let noFocusRunner = makeRunner(frontmost: { nil })
        XCTAssertTrue(begin(runner: noFocusRunner, anchor: false))
        let noFocus = await noFocusRunner.pasteSelectedOutcome(original)
        XCTAssertEqual(noFocus, .fallbackCopied)
        XCTAssertEqual(copied.last, original)
    }
}
