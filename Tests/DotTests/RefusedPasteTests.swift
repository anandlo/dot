import AppKit
import IOKit.hid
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

    enum Counting {
        case atOnce, onRequest, never
    }

    private let lock = NSLock()
    private let trusted: Bool
    private let postAccess: IOHIDAccessType
    private let window: Duration
    /// Runs while the second answer is being read, when the person might act.
    private let duringTheAsk: (@Sendable (FakeMac) -> Void)?
    private var counting: Counting
    private var count: UInt32 = 0
    private var uncounted: UInt32 = 0
    private var keys: [Key] = []
    private var requests = 0
    private var mainThreadReads: [Bool] = []
    private var answersRead = 0
    private var front = RefusedPasteTests.mail

    init(
        trusted: Bool = true,
        postAccess: IOHIDAccessType = kIOHIDAccessTypeGranted,
        counting: Counting = .atOnce,
        window: Duration = .seconds(1),
        duringTheAsk: (@Sendable (FakeMac) -> Void)? = nil
    ) {
        self.trusted = trusted
        self.postAccess = postAccess
        self.counting = counting
        self.window = window
        self.duringTheAsk = duringTheAsk
    }

    var posted: [Key] { locked { keys } }
    var promptsShown: Int { locked { requests } }
    var accessAsks: Int { locked { answersRead } }
    var readsOnTheMainThread: [Bool] { locked { mainThreadReads } }
    var frontmost: FrontmostApp { locked { front } }

    func switchTo(_ app: FrontmostApp) {
        locked { front = app }
    }

    func countTheKeyDown() {
        locked { counting = .atOnce }
    }

    var system: Paste.System {
        var system = Paste.System()
        system.trusted = { [self] in
            let onMain = Thread.isMainThread
            return locked {
                mainThreadReads.append(onMain)
                return trusted
            }
        }
        system.postAccess = { [self] in
            let onMain = Thread.isMainThread
            duringTheAsk?(self)
            return locked {
                mainThreadReads.append(onMain)
                answersRead += 1
                return postAccess
            }
        }
        system.keyDowns = { [self] in
            locked {
                if counting == .atOnce {
                    count += uncounted
                    uncounted = 0
                }
                return count
            }
        }
        system.countWindow = window
        system.post = { [self] event in
            let key = Key(
                code: event.getIntegerValueField(.keyboardEventKeycode),
                down: event.type == .keyDown,
                command: event.flags.contains(.maskCommand)
            )
            locked {
                keys.append(key)
                if key.down { uncounted += 1 }
            }
        }
        system.askForAccess = { [self] in locked { requests += 1 } }
        system.frontmost = { [self] in frontmost }
        return system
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

    // MARK: - The answers and the key press

    private static let commandV = [
        FakeMac.Key(code: 9, down: true, command: true),
        FakeMac.Key(code: 9, down: false, command: true),
    ]

    /// An entry removed while Dot runs leaves the first answer saying yes and
    /// turns the second to unknown. A disabled one turns it to denied.
    func testBothAnswersAreNeededToPost() async {
        let cases: [(trusted: Bool, post: IOHIDAccessType, granted: Bool)] = [
            (true, kIOHIDAccessTypeGranted, true),
            (true, kIOHIDAccessTypeUnknown, false),
            (true, kIOHIDAccessTypeDenied, false),
            (false, kIOHIDAccessTypeGranted, false),
        ]
        for (trusted, post, granted) in cases {
            let mac = FakeMac(trusted: trusted, postAccess: post)

            let access = await mac.system.access()
            let outcome = await Paste.pasteCommandAsync(mac.system, access: access)

            let name = "trusted \(trusted), post access \(post.rawValue)"
            XCTAssertEqual(access.granted, granted, name)
            XCTAssertEqual(access.trusted, trusted, name)
            XCTAssertEqual(access.postAccess, post == kIOHIDAccessTypeGranted, name)
            XCTAssertEqual(outcome, granted ? .sent : .notPermitted, name)
            XCTAssertEqual(mac.posted, granted ? Self.commandV : [], name)
        }
    }

    func testTheAnswersAreReadOffTheMainThread() async {
        let mac = FakeMac()

        _ = await mac.system.access()

        XCTAssertEqual(mac.readsOnTheMainThread, [false, false])
    }

    func testTheCountIsLoggedAfterwardsWithoutHoldingThePaste() async throws {
        let mac = FakeMac(counting: .onRequest, window: .seconds(10))

        let outcome = await Paste.pasteCommandAsync(mac.system, access: await mac.system.access())

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(try countLines().count, 0, "the paste waited for the count")
        mac.countTheKeyDown()
        await waitUntil("counted") { ((try? self.countLines()) ?? []).count == 1 }
        let line = try XCTUnwrap(countLines().first)
        XCTAssertEqual(Set(line.keys), ["ts", "level", "event", "counted", "ms"])
        XCTAssertEqual(line["counted"] as? Bool, true)
        let milliseconds = try XCTUnwrap(line["ms"] as? Int)
        XCTAssertTrue((0 ..< 10000).contains(milliseconds), "\(milliseconds)")
    }

    func testAKeyDownThatIsNeverCountedIsStillSentAndSaidSo() async throws {
        let mac = FakeMac(counting: .never)

        let outcome = await Paste.pasteCommandAsync(mac.system, access: await mac.system.access())

        XCTAssertEqual(outcome, .sent)
        await waitUntil("given up") { ((try? self.countLines()) ?? []).count == 1 }
        let line = try XCTUnwrap(countLines().first)
        XCTAssertEqual(line["counted"] as? Bool, false)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(line["ms"] as? Int), 1000)
    }

    // MARK: - The routes

    /// The permission was there at launch and the entry has since been removed
    /// or disabled.
    func testEveryRouteSeesARemovedOrDisabledEntryBeforePosting() async throws {
        for route in Route.allCases {
            for post in [kIOHIDAccessTypeUnknown, kIOHIDAccessTypeDenied] {
                let mac = FakeMac(postAccess: post)
                let rig = makeRig(mac)

                await run(route, on: rig)

                try assertCopiedInstead(route, rig)
                XCTAssertEqual(mac.posted, [], "\(route)")
                XCTAssertEqual(mac.promptsShown, asksForAccess(route) ? 1 : 0, "\(route): prompt")
                XCTAssertEqual(mac.accessAsks, 1, "\(route)")
                XCTAssertEqual(mac.readsOnTheMainThread, [false, false], "\(route)")
                XCTAssertEqual(try countLines().count, 0, "\(route)")
            }
        }
    }

    func testTheAccessibilityPromptIsShownOnceASession() async throws {
        let mac = FakeMac(postAccess: kIOHIDAccessTypeUnknown)
        let rig = makeRig(mac)

        await run(.palette, on: rig)
        await run(.autoPaste, on: rig)

        XCTAssertEqual(mac.promptsShown, 1)
    }

    func testEveryRouteReportsAPasteThatWentOutAsPasted() async throws {
        for route in Route.allCases {
            let mac = FakeMac()
            let rig = makeRig(mac)

            await run(route, on: rig)
            await waitUntil("\(route) counted") { ((try? self.countLines()) ?? []).count == 1 }

            XCTAssertEqual(mac.posted, Self.commandV, "\(route)")
            XCTAssertEqual(mac.promptsShown, 0, "\(route)")
            XCTAssertEqual(mac.accessAsks, 1, "\(route)")
            XCTAssertEqual(mac.readsOnTheMainThread, [false, false], "\(route)")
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

    // MARK: - The wait for the answers

    func testAnAutoPasteDoesNotFollowThePersonToAnotherApp() async throws {
        let safari = FrontmostApp(processIdentifier: 43, bundleIdentifier: "com.apple.Safari")
        let mac = FakeMac(duringTheAsk: { $0.switchTo(safari) })
        let rig = makeRig(mac)

        await run(.autoPaste, on: rig)

        XCTAssertEqual(mac.posted, [])
        XCTAssertEqual(delivery(rig), .copied)
        XCTAssertTrue(try events(logLines()).contains("autopaste.skipped.appChanged"))
    }

    func testTheCardPasteSeesDotComingForwardDuringTheWait() async throws {
        let dot = FrontmostApp(processIdentifier: 1_000_000, bundleIdentifier: "com.example.dot")
        let mac = FakeMac(duringTheAsk: { $0.switchTo(dot) })
        let rig = makeRig(mac)

        await run(.cardPaste, on: rig)

        XCTAssertEqual(mac.posted, [])
        XCTAssertEqual(rig.runner.card?.phase, .copied(versionID: 1))
        XCTAssertTrue(try logLines().contains { $0["reason"] as? String == "dot_frontmost" })
    }

    func testAutoPasteSwitchedOffAsksNothing() async throws {
        let mac = FakeMac()
        let rig = makeRig(mac, autoPaste: false)

        await run(.autoPaste, on: rig)

        XCTAssertEqual(mac.accessAsks, 0)
        XCTAssertEqual(mac.posted, [])
        XCTAssertEqual(delivery(rig), .copied)
    }

    // MARK: - Support

    private func asksForAccess(_ route: Route) -> Bool {
        route == .autoPaste || route == .palette
    }

    private func assertCopiedInstead(_ route: Route, _ rig: Rig) throws {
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
        let named = lines.filter { $0["reason"] as? String == "accessibility_missing" }
        XCTAssertEqual(named.count, 1, "\(route): \(events(lines))")
        XCTAssertEqual(named.first?["ax_trusted"] as? Bool, true, "\(route)")
        XCTAssertEqual(named.first?["post_access"] as? Bool, false, "\(route)")
        for line in lines {
            XCTAssertFalse("\(line)".contains(text), "\(route): a log line carries the words")
        }
    }

    private func countLines() throws -> [[String: Any]] {
        try logLines().filter { $0["event"] as? String == "paste.counted" }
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

    private func makeRig(_ mac: FakeMac, autoPaste: Bool = true) -> Rig {
        let historyURL = directory.appendingPathComponent("history-\(UUID().uuidString).json")
        HistoryStore.saveEntries(
            [HistoryStore.Entry(text: Self.words, addedAt: Date())], to: historyURL, limit: 10
        )
        var config = DotConfig.default
        config.autoPaste = autoPaste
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
            sendPasteCommand: { await Paste.pasteCommandAsync(system, access: $0) },
            askAccess: { await system.access() },
            bundleIdentifier: { _ in "com.apple.mail" },
            frontmost: { mac.frontmost.processIdentifier },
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
