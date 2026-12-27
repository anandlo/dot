import AppKit
import XCTest

@testable import Dot
@testable import DotCore

/// macOS as one paste sees it. Nothing here reaches the real event system.
private final class FakeMac: @unchecked Sendable {
    struct Key: Equatable {
        var code: Int64
        var down: Bool
        var command: Bool
    }

    private let lock = NSLock()
    private var answers = (trusted: true, mayPost: true)
    private var takesKeys = true
    private var readsBeforeCount = 0
    private var count: UInt32 = 0
    private var uncounted = 0
    private var keys: [Key] = []
    private var requests = 0
    /// How many times `mayPost` still says yes before it says no.
    private var yesAnswersLeft: Int

    init(
        trusted: Bool = true,
        mayPost: Bool = true,
        takesKeys: Bool = true,
        readsBeforeCount: Int = 0,
        yesAnswersLeft: Int = .max
    ) {
        self.yesAnswersLeft = yesAnswersLeft
        answers = (trusted, mayPost)
        self.takesKeys = takesKeys
        self.readsBeforeCount = readsBeforeCount
    }

    var posted: [Key] { locked { keys } }
    var asked: Int { locked { requests } }

    var system: Paste.System {
        var system = Paste.System()
        system.trusted = { [self] in locked { answers.trusted } }
        system.mayPost = { [self] in
            locked {
                defer { yesAnswersLeft -= 1 }
                return answers.mayPost && yesAnswersLeft > 0
            }
        }
        system.keyDowns = { [self] in locked { read() } }
        system.post = { [self] event in
            let key = Key(
                code: event.getIntegerValueField(.keyboardEventKeycode),
                down: event.type == .keyDown,
                command: event.flags.contains(.maskCommand)
            )
            locked {
                keys.append(key)
                if key.down, takesKeys { uncounted += 1 }
            }
        }
        system.askForAccess = { [self] in locked { requests += 1 } }
        system.frontmost = { RefusedPasteTests.mail }
        return system
    }

    /// The count, which may show a taken key down only after some reads.
    private func read() -> UInt32 {
        if uncounted > 0 {
            if readsBeforeCount > 0 {
                readsBeforeCount -= 1
            } else {
                count += UInt32(uncounted)
                uncounted = 0
            }
        }
        return count
    }

    private func locked<Value>(_ work: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }
}

/// A paste macOS does not take is never reported as pasted, on any route.
@MainActor
final class RefusedPasteTests: XCTestCase {
    nonisolated static let mail = FrontmostApp(processIdentifier: 42, bundleIdentifier: "com.apple.mail")

    private static let words = "please send the agenda before the meeting on friday"
    private static let version = "Please send the agenda before Friday's meeting."

    private enum Route: CaseIterable {
        case cardPaste, pasteAgain, shortcut, autoPaste, palette
    }

    private final class Clipboard {
        var writes: [String] = []
    }

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let runner: RewriteRunner
        let clipboard: Clipboard
    }

    private var directory: URL!
    private var previousLogURL: URL?
    private var huds: [HUD] = []

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-refused-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        previousLogURL = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent(Log.fileName)))
    }

    override func tearDown() async throws {
        huds.forEach { $0.hide() }
        huds = []
        Log.shared.flush()
        if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: - The key press

    private static let commandV = [
        FakeMac.Key(code: 9, down: true, command: true),
        FakeMac.Key(code: 9, down: false, command: true),
    ]

    func testACountedKeyDownIsSent() async {
        let mac = FakeMac()

        let outcome = await Paste.pasteCommandAsync(mac.system)

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(mac.posted, Self.commandV)
    }

    func testAKeyDownThatIsNeverCountedIsRefusedAndStillReleased() async {
        let mac = FakeMac(takesKeys: false)

        let outcome = await Paste.pasteCommandAsync(mac.system)

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(mac.posted, Self.commandV)
    }

    func testACountThatRisesLateIsStillSent() async {
        let mac = FakeMac(readsBeforeCount: 4)

        let outcome = await Paste.pasteCommandAsync(mac.system)

        XCTAssertEqual(outcome, .sent)
    }

    /// A cancelled task cannot wait for the count, so it claims no refusal.
    func testACancelledPasteClaimsNoRefusal() async {
        let mac = FakeMac(takesKeys: false)
        let system = mac.system

        let task = Task { await Paste.pasteCommandAsync(system) }
        task.cancel()
        let outcome = await task.value

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(mac.posted, Self.commandV)
    }

    func testEitherPermissionAnswerStopsThePost() async {
        for mac in [FakeMac(trusted: false), FakeMac(mayPost: false)] {
            XCTAssertFalse(mac.system.granted)
            let outcome = await Paste.pasteCommandAsync(mac.system)
            XCTAssertEqual(outcome, .notPermitted)
            XCTAssertEqual(mac.posted, [])
        }
        XCTAssertTrue(FakeMac().system.granted)
    }

    // MARK: - The routes

    /// Both answers still say yes, and macOS drops the event.
    func testEveryRouteReportsAPasteMacOSDropsAsNotPasted() async throws {
        for route in Route.allCases {
            let mac = FakeMac(takesKeys: false)
            let rig = makeRig(mac)

            await run(route, on: rig)

            try assertCopiedInstead(route, rig, reason: "post_refused", trusted: true, mayPost: true)
            XCTAssertEqual(mac.posted, Self.commandV, "\(route)")
            XCTAssertEqual(mac.asked, asksForAccess(route) ? 1 : 0, "\(route): Accessibility request")
        }
    }

    /// The permission was there at launch and one answer now says it is gone.
    func testEveryRouteSeesAWithdrawnPermissionBeforePosting() async throws {
        for route in Route.allCases {
            let mac = FakeMac(mayPost: false)
            let rig = makeRig(mac)

            await run(route, on: rig)

            try assertCopiedInstead(
                route, rig, reason: "accessibility_missing", trusted: true, mayPost: false
            )
            XCTAssertEqual(mac.posted, [], "\(route)")
            XCTAssertEqual(mac.asked, asksForAccess(route) ? 1 : 0, "\(route): Accessibility request")
        }
    }

    /// The permission goes between the route's own check and the post.
    func testEveryRouteReportsAPermissionWithdrawnBeforeThePost() async throws {
        for route in Route.allCases {
            let mac = FakeMac(yesAnswersLeft: 1)
            let rig = makeRig(mac)

            await run(route, on: rig)

            try assertCopiedInstead(
                route, rig, reason: "accessibility_missing", trusted: true, mayPost: false
            )
            XCTAssertEqual(mac.posted, [], "\(route)")
            XCTAssertEqual(mac.asked, asksForAccess(route) ? 1 : 0, "\(route): Accessibility request")
        }
    }

    func testTheAccessibilityPromptIsShownOnceASession() async throws {
        let mac = FakeMac(takesKeys: false)
        let rig = makeRig(mac)

        await run(.palette, on: rig)
        await run(.autoPaste, on: rig)

        XCTAssertEqual(mac.asked, 1)
    }

    func testEveryRouteReportsATakenPasteAsPasted() async throws {
        for route in Route.allCases {
            let mac = FakeMac()
            let rig = makeRig(mac)

            await run(route, on: rig)

            XCTAssertEqual(mac.posted, Self.commandV, "\(route)")
            XCTAssertEqual(mac.asked, 0, "\(route)")
            XCTAssertEqual(rig.clipboard.writes, [route == .cardPaste ? Self.version : Self.words], "\(route)")
            let lines = try logLines()
            // Auto-paste has never logged a line of its own for a paste that went out.
            XCTAssertEqual(
                lines.contains { isPastedLine($0) }, route != .autoPaste, "\(route): \(events(lines))"
            )
            XCTAssertFalse(lines.contains { $0["reason"] != nil }, "\(route): \(events(lines))")
            XCTAssertFalse(
                events(lines).contains { $0.hasPrefix("autopaste.skipped") }, "\(route): \(events(lines))"
            )
            switch route {
            case .cardPaste:
                XCTAssertEqual(rig.runner.card?.phase, .applied(versionID: 1))
                XCTAssertNil(rig.runner.card?.note)
                XCTAssertEqual(feedback(rig), .pasted)
            case .pasteAgain, .shortcut:
                XCTAssertEqual(delivery(rig), .pasted, "\(route)")
                XCTAssertEqual(feedback(rig), .pasted, "\(route)")
            case .autoPaste, .palette:
                XCTAssertEqual(delivery(rig), .pasted, "\(route)")
                XCTAssertNil(feedback(rig), "\(route)")
            }
        }
    }

    // MARK: - Support

    private func asksForAccess(_ route: Route) -> Bool {
        route == .autoPaste || route == .palette
    }

    private func assertCopiedInstead(
        _ route: Route,
        _ rig: Rig,
        reason: String,
        trusted: Bool,
        mayPost: Bool
    ) throws {
        let text = route == .cardPaste ? Self.version : Self.words
        XCTAssertEqual(rig.clipboard.writes.last, text, "\(route): the words are not on the clipboard")
        XCTAssertEqual(feedback(rig), .fallbackCopied, "\(route): the card does not say it could not paste")
        if route == .cardPaste {
            XCTAssertEqual(rig.runner.card?.phase, .copied(versionID: 1))
            XCTAssertEqual(rig.runner.card?.note, RewriteCard.pasteFailedNote)
        } else {
            XCTAssertEqual(delivery(rig), .copied, "\(route)")
        }
        let lines = try logLines()
        XCTAssertFalse(lines.contains { isPastedLine($0) }, "\(route): \(events(lines))")
        let named = lines.filter { $0["reason"] as? String == reason }
        XCTAssertEqual(named.count, 1, "\(route): \(events(lines))")
        XCTAssertEqual(named.first?["ax_trusted"] as? Bool, trusted, "\(route)")
        XCTAssertEqual(named.first?["post_access"] as? Bool, mayPost, "\(route)")
        for line in lines {
            XCTAssertFalse("\(line)".contains(text), "\(route): a log line carries the words")
        }
    }

    private func isPastedLine(_ line: [String: Any]) -> Bool {
        switch line["event"] as? String {
        case "rewrite.version.pastedByCommand", "transcript.pasted.again": true
        case "palette.inserted": line["delivery"] as? String == "pasted"
        default: false
        }
    }

    private func delivery(_ rig: Rig) -> HUDDelivery? {
        guard case .transcript(_, let delivery, _, _) = rig.hud.debugModel.mode else { return nil }
        return delivery
    }

    private func feedback(_ rig: Rig) -> HUDActionOutcome? {
        guard let feedback = rig.hud.debugModel.actionFeedback, feedback.action == .paste else { return nil }
        return feedback.outcome
    }

    private func makeRig(_ mac: FakeMac) -> Rig {
        let historyURL = directory.appendingPathComponent("history-\(UUID().uuidString).json")
        HistoryStore.saveEntries(
            [HistoryStore.Entry(text: Self.words, addedAt: Date())], to: historyURL, limit: 10
        )
        var config = DotConfig.default
        config.autoPaste = true
        config.outputGrammarEnabled = false
        // With chips on the card, the feedback has to outlast the layer arriving.
        config.assistant.rewrite.enabled = true
        let system = mac.system
        let clipboard = Clipboard()
        let fields = FakeTextFieldAccess(document: "")
        fields.hasFocusedField = false
        let hud = HUD(offscreen: true)
        huds.append(hud)
        let runner = RewriteRunner(
            factory: RewriteFactorySpy(provider: RewriteStreamSpy(deltas: [])),
            textFields: fields,
            copy: { clipboard.writes.append($0) },
            sendPasteCommand: { await Paste.pasteCommandAsync(system) },
            accessibilityGranted: { system.granted },
            permissionFields: { system.permissionFields },
            bundleIdentifier: { _ in "com.apple.mail" },
            frontmost: { 42 },
            ownProcessIdentifier: 1_000_000,
            ownBundleIdentifier: "com.example.dot",
            applicationName: { _ in "Mail" }
        )
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: historyURL,
            readsStoredConfiguration: false,
            configuration: config,
            textFields: fields,
            copyToClipboard: { clipboard.writes.append($0) }
        )
        delegate.suppressMenuRefreshForTesting(true)
        delegate.pasteSystem = system
        delegate.setRewriteRunnerForTesting(runner)
        delegate.installHUDActions()
        return Rig(delegate: delegate, hud: hud, runner: runner, clipboard: clipboard)
    }

    /// Takes the route and waits for the card or the log to say how it ended.
    private func run(_ route: Route, on rig: Rig) async {
        // Each route writes its own log, so one route's lines cannot satisfy another.
        let url = directory.appendingPathComponent("\(UUID().uuidString).jsonl")
        XCTAssertTrue(Log.shared.openFile(at: url))
        switch route {
        case .cardPaste:
            rig.hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:05")
            XCTAssertTrue(rig.runner.restore(
                original: Self.words,
                saved: RewriteSnapshot(
                    versions: [RewriteVersion(
                        id: 1, origin: .style("concise"), title: "Concise", text: Self.version
                    )],
                    selectedVersionID: 1
                ),
                configuration: .default
            ))
            rig.hud.actions.pasteVersion?(1, rig.runner.currentTake, Self.version)
            await waitUntil("\(route) ended") { self.feedback(rig) != nil }
        case .pasteAgain:
            rig.hud.actions.paste?()
            await waitUntil("\(route) ended") { self.feedback(rig) != nil }
        case .shortcut:
            rig.delegate.hotkeyFired(GlobalHotkeyManager.pasteIdentifier)
            await waitUntil("\(route) ended") { self.feedback(rig) != nil }
        case .autoPaste:
            rig.delegate.setFrontmostAtPressForTesting(Self.mail)
            rig.delegate.debugHandleTranscriptForTesting(Self.words)
            await waitUntil("\(route) ended") {
                ((try? self.logLines()) ?? []).contains { $0["event"] as? String == "rewrite.offered" }
            }
        case .palette:
            rig.delegate.insertFromPaletteForTesting(Self.words)
            await waitUntil("\(route) ended") {
                ((try? self.logLines()) ?? []).contains {
                    ($0["event"] as? String)?.hasPrefix("palette.inserted") == true
                }
            }
        }
    }

    private func logLines() throws -> [[String: Any]] {
        Log.shared.flush()
        let url = try XCTUnwrap(Log.shared.url)
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    private func events(_ lines: [[String: Any]]) -> [String] {
        lines.compactMap { $0["event"] as? String }
    }

    private func waitUntil(_ message: String, condition: @escaping @MainActor () -> Bool) async {
        let expectation = expectation(description: message)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        nonisolated(unsafe) var fulfilled = false
        timer.setEventHandler {
            MainActor.assumeIsolated {
                guard !fulfilled, condition() else { return }
                fulfilled = true
                expectation.fulfill()
            }
        }
        timer.resume()
        defer { timer.cancel() }
        await fulfillment(of: [expectation], timeout: 8)
    }
}
