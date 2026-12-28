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
    private var duringTheAsk: (@Sendable (FakeMac) -> Void)?
    /// Runs as the key goes back up, before the paste has its outcome.
    private var duringTheKey: (@Sendable (FakeMac) -> Void)?
    private var pasteboard: [String] = []
    private var changes = 0
    private var pasteboardAtKeyDown: String?
    private var quitting = false
    private var counting: Counting
    private var count: UInt32 = 0
    private var uncounted: UInt32 = 0
    private var keys: [Key] = []
    private var requests = 0
    private var mainThreadReads: [Bool] = []
    private var answersRead = 0
    private var front: FrontmostApp? = RefusedPasteTests.mail
    private var changeCountReads = 0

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
    var frontmost: FrontmostApp? { locked { front } }
    var changesRead: Int { locked { changeCountReads } }

    func loseTheFrontmostApp() {
        locked { front = nil }
    }

    func switchTo(_ app: FrontmostApp) {
        locked { front = app }
    }

    func countTheKeyDown() {
        locked { counting = .atOnce }
    }

    func stopCounting() {
        locked { counting = .never }
    }

    func setDuringTheKey(_ work: @escaping @Sendable (FakeMac) -> Void) {
        locked { duringTheKey = work }
    }

    /// Dot's own writes to the pasteboard, oldest first.
    private(set) var writes: [String] = []
    var clipboard: String? { locked { pasteboard.last } }
    var clipboardAtKeyDown: String? { locked { pasteboardAtKeyDown } }
    var quitBegun: Bool { locked { quitting } }

    func write(_ text: String) {
        locked {
            writes.append(text)
            pasteboard.append(text)
            changes += 1
        }
    }

    func personCopies(_ text: String) {
        locked {
            pasteboard.append(text)
            changes += 1
        }
    }

    func beginQuit() {
        locked { quitting = true }
    }

    func setDuringTheAsk(_ work: @escaping @Sendable (FakeMac) -> Void) {
        locked { duringTheAsk = work }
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
            locked { duringTheAsk }?(self)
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
                if key.down {
                    uncounted += 1
                    pasteboardAtKeyDown = pasteboard.last
                }
            }
            if !key.down { locked { duringTheKey }?(self) }
        }
        system.askForAccess = { [self] in locked { requests += 1 } }
        system.frontmost = { [self] in frontmost }
        system.clipboardChanges = { [self] in
            locked {
                changeCountReads += 1
                return changes
            }
        }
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

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let runner: RewriteRunner
        let mac: FakeMac
        let fields: FakeTextFieldAccess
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

    /// Either answer can be stale. Chromium commit 7474294381a3 reports that an
    /// entry removed while an app runs leaves the first saying yes, and in the
    /// field a grant given while Dot ran left the second saying no. Only the
    /// key-down count tells those two apart.
    func testWhatEachPairOfAnswersDoes() async {
        let granted = kIOHIDAccessTypeGranted
        let unknown = kIOHIDAccessTypeUnknown
        let denied = kIOHIDAccessTypeDenied
        let cases: [(Bool, IOHIDAccessType, FakeMac.Counting, Paste.Outcome)] = [
            (true, granted, .atOnce, .sent),
            (true, granted, .never, .sent),
            (true, unknown, .atOnce, .sent),
            (true, unknown, .never, .refused),
            (true, denied, .atOnce, .sent),
            (true, denied, .never, .refused),
            (false, granted, .atOnce, .notPermitted),
            (false, unknown, .atOnce, .notPermitted),
        ]
        for (trusted, post, counting, expected) in cases {
            let mac = FakeMac(
                trusted: trusted, postAccess: post, counting: counting, window: .milliseconds(50)
            )

            let access = await mac.system.access()
            let outcome = await Paste.pasteCommandAsync(mac.system, access: access)

            let name = "trusted \(trusted), post access \(post.rawValue), \(counting)"
            XCTAssertEqual(access.trusted, trusted, name)
            XCTAssertEqual(access.postAccess, post == granted, name)
            XCTAssertEqual(outcome, expected, name)
            XCTAssertEqual(mac.posted, trusted ? Self.commandV : [], name)
        }
    }

    func testADisputedKeyGoesBackUpBeforeItIsCounted() async throws {
        let mac = FakeMac(
            postAccess: kIOHIDAccessTypeUnknown, counting: .onRequest, window: .seconds(10)
        )
        let access = await mac.system.access()
        let paste = Task { @MainActor in
            await Paste.pasteCommandAsync(mac.system, access: access)
        }

        await waitUntil("both halves of the key") { mac.posted == Self.commandV }
        mac.countTheKeyDown()
        let outcome = await paste.value

        XCTAssertEqual(outcome, .sent)
        await waitUntil("counted") { ((try? self.countLines()) ?? []).count == 1 }
        XCTAssertEqual(try countLines().first?["counted"] as? Bool, true)
    }

    /// A removal after a grant looks to both answers exactly like the grant.
    func testAKeyOnceTakenDoesNotExcuseTheNextFromTheCount() async {
        let mac = FakeMac(postAccess: kIOHIDAccessTypeUnknown, window: .milliseconds(100))
        let rig = makeRig(mac)

        await finish(.pasteAgain, on: rig)
        XCTAssertEqual(delivery(rig), .pasted)
        mac.stopCounting()
        await finish(.pasteAgain, on: rig)

        XCTAssertEqual(delivery(rig), .copied, "an entry removed since was excused by the earlier paste")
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

    func testNoRoutePostsWhenTheFirstAnswerIsNo() async throws {
        for route in Route.allCases {
            let mac = FakeMac(trusted: false)
            let rig = makeRig(mac)

            await run(route, on: rig)

            try assertCopiedInstead(route, rig, reason: "accessibility_missing", access: (false, true))
            XCTAssertEqual(mac.posted, [], "\(route)")
            XCTAssertEqual(mac.promptsShown, asksForAccess(route) ? 1 : 0, "\(route): prompt")
            XCTAssertEqual(mac.accessAsks, 1, "\(route)")
            XCTAssertEqual(mac.readsOnTheMainThread, [false, false], "\(route)")
            XCTAssertEqual(try countLines().count, 0, "\(route)")
        }
    }

    /// The permission was there at launch and the entry has since been removed
    /// or disabled: the key goes out and macOS does not count it.
    func testEveryRouteCallsADisputedKeyThatIsNotCountedRefused() async throws {
        for route in Route.allCases {
            for post in [kIOHIDAccessTypeUnknown, kIOHIDAccessTypeDenied] {
                let mac = FakeMac(postAccess: post, counting: .never, window: .milliseconds(100))
                let rig = makeRig(mac)

                await run(route, on: rig)

                try assertCopiedInstead(route, rig, reason: "post_refused", access: (true, false))
                XCTAssertEqual(mac.posted, Self.commandV, "\(route)")
                XCTAssertEqual(mac.promptsShown, asksForAccess(route) ? 1 : 0, "\(route): prompt")
                XCTAssertEqual(mac.accessAsks, 1, "\(route)")
                XCTAssertEqual(try countLines().first?["counted"] as? Bool, false, "\(route)")
            }
        }
    }

    /// The permission was given while Dot was running.
    func testEveryRouteCallsADisputedKeyThatIsCountedPasted() async throws {
        for route in Route.allCases {
            for post in [kIOHIDAccessTypeUnknown, kIOHIDAccessTypeDenied] {
                let mac = FakeMac(postAccess: post, counting: .onRequest, window: .seconds(10))
                let rig = makeRig(mac)
                startLog()

                trigger(route, on: rig)
                await waitUntil("\(route) key out") { mac.posted == Self.commandV }
                XCTAssertNil(feedback(rig), "\(route): reported before the count")
                XCTAssertFalse(try logLines().contains { isPastedLine($0) }, "\(route)")
                mac.countTheKeyDown()
                await waitForTheEnd(route, on: rig)

                try assertPasted(route, rig)
            }
        }
    }

    func testAnAgreeingPasteDoesNotWaitForTheCount() async throws {
        for route in Route.allCases {
            let mac = FakeMac(counting: .never, window: .seconds(10))
            let rig = makeRig(mac)

            await run(route, on: rig)

            try assertPasted(route, rig)
            mac.countTheKeyDown()
            await waitUntil("\(route) count ended") { ((try? self.countLines()) ?? []).count == 1 }
        }
    }

    func testTheAccessibilityPromptIsShownOnceASession() async throws {
        let macs = [
            FakeMac(trusted: false),
            FakeMac(
                postAccess: kIOHIDAccessTypeUnknown, counting: .never, window: .milliseconds(100)
            ),
        ]
        for mac in macs {
            let rig = makeRig(mac)

            await run(.palette, on: rig)
            await run(.autoPaste, on: rig)

            XCTAssertEqual(mac.promptsShown, 1)
        }
    }

    func testEveryRouteReportsAPasteThatWentOutAsPasted() async throws {
        for route in Route.allCases {
            let mac = FakeMac()
            let rig = makeRig(mac)

            await run(route, on: rig)
            await waitUntil("\(route) counted") { ((try? self.countLines()) ?? []).count == 1 }

            try assertPasted(route, rig)
        }
    }

    // MARK: - Quitting, another card and the clipboard while a key is counted

    /// Lets the person act while a key that has gone out has no outcome yet.
    private func actDuringTheKey(on rig: Rig, _ work: @escaping @MainActor @Sendable () -> Void) {
        rig.mac.setDuringTheKey { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { work() }
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
            }
        }
    }

    /// Taken and refused, both with the two answers disagreeing.
    private static let disputed: [FakeMac.Counting] = [.atOnce, .never]

    private func disputedMac(_ counting: FakeMac.Counting) -> FakeMac {
        FakeMac(postAccess: kIOHIDAccessTypeUnknown, counting: counting, window: .milliseconds(100))
    }

    func testAQuitBegunWhileTheKeyIsCountedChangesNothingOnTheCard() async throws {
        for route in Route.allCases {
            for counting in Self.disputed {
                for quit in Quit.allCases {
                    let mac = disputedMac(counting)
                    let rig = makeRig(mac)
                    let delegate = rig.delegate
                    actDuringTheKey(on: rig) {
                        mac.beginQuit()
                        Self.begin(quit, delegate)
                    }
                    let name = "\(route) \(counting) \(quit)"
                    startLog()

                    trigger(route, on: rig)
                    await waitUntil("\(name) over") {
                        self.events((try? self.logLines()) ?? []).contains {
                            $0 == "paste.unreported" || $0 == "transcription.cancelled"
                        }
                    }

                    XCTAssertEqual(mac.posted, Self.commandV, name)
                    XCTAssertNil(feedback(rig), name)
                    XCTAssertEqual(mac.promptsShown, 0, name)
                    XCTAssertFalse(try logLines().contains { isPastedLine($0) }, name)
                    XCTAssertFalse(try logLines().contains { $0["reason"] as? String == "post_refused" }, name)
                    if route == .cardPaste {
                        XCTAssertEqual(rig.runner.card?.phase, .offered, name)
                        XCTAssertNil(rig.runner.card?.note, name)
                    } else {
                        XCTAssertNil(delivery(rig), name)
                    }
                }
            }
        }
    }

    private static let newer = "the words of a take that came after"

    /// Auto-paste is left out: a record press is ignored while it delivers.
    func testANewerCardIsNotCoveredByAnEarlierPastesReport() async throws {
        for route in [Route.cardPaste, .pasteAgain, .shortcut, .palette] {
            for counting in Self.disputed {
                let mac = disputedMac(counting)
                let rig = makeRig(mac)
                let hud = rig.hud
                actDuringTheKey(on: rig) {
                    hud.showTranscript(text: Self.newer, delivery: .copied, elapsed: nil)
                }
                let name = "\(route) \(counting)"
                startLog()

                trigger(route, on: rig)
                await waitForTheEnd(route, on: rig, byTheLog: true)

                XCTAssertEqual(shownWords(rig), Self.newer, name)
                XCTAssertNil(feedback(rig), name)
                XCTAssertEqual(
                    mac.promptsShown, route == .palette && counting == .never ? 1 : 0, name
                )
            }
        }
    }

    func testACardThatOnlyTimedOutStillGetsTheReport() async throws {
        for route in [Route.pasteAgain, .shortcut, .palette] {
            for counting in Self.disputed {
                let mac = disputedMac(counting)
                let rig = makeRig(mac)
                let hud = rig.hud
                hud.showTranscript(text: Self.newer, delivery: .copied, elapsed: nil)
                actDuringTheKey(on: rig) { hud.hide() }
                let name = "\(route) \(counting)"

                await run(route, on: rig)

                XCTAssertTrue(rig.hud.isVisible, name)
                XCTAssertEqual(shownWords(rig), Self.words, name)
                XCTAssertEqual(delivery(rig), counting == .atOnce ? .pasted : .copied, name)
            }
        }
    }

    func testWhatIsCopiedWhileTheKeyIsCountedStays() async throws {
        for route in Route.allCases {
            for counting in Self.disputed {
                let mac = disputedMac(counting)
                let rig = makeRig(mac)
                actDuringTheKey(on: rig) { mac.personCopies(Self.meanwhile) }

                await run(route, on: rig)

                XCTAssertEqual(mac.posted, Self.commandV, "\(route) \(counting)")
                XCTAssertEqual(mac.clipboard, Self.meanwhile, "\(route) \(counting)")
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

    // MARK: - Quitting during the wait

    private enum Quit: CaseIterable {
        case pending, terminating
    }

    private static func begin(_ quit: Quit, _ delegate: AppDelegate) {
        switch quit {
        case .pending: delegate.setQuitPendingForTesting(true)
        case .terminating: delegate.setTerminatingForTesting(true)
        }
    }

    /// Lets the person act during a route's wait: during the permission read,
    /// or, on the palette, after it and before the key, while the app is
    /// brought forward again.
    private func act(during route: Route, on rig: Rig, _ work: @escaping @MainActor @Sendable () -> Void) {
        rig.mac.setDuringTheAsk { _ in
            if route == .palette {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
                    MainActor.assumeIsolated { work() }
                }
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
            }
        }
    }

    func testAQuitBegunDuringTheWaitPostsNoKeyAndLeavesTheCard() async throws {
        for quit in Quit.allCases {
            for route in [Route.pasteAgain, .shortcut, .palette] {
                let mac = FakeMac()
                let rig = makeRig(mac)
                let delegate = rig.delegate
                act(during: route, on: rig) { Self.begin(quit, delegate) }
                startLog()

                trigger(route, on: rig)
                await waitUntil("\(route) \(quit) abandoned") {
                    ((try? self.logLines()) ?? []).contains { $0["event"] as? String == "paste.abandoned" }
                }

                XCTAssertEqual(mac.posted, [], "\(route) \(quit)")
                XCTAssertEqual(mac.clipboard, Self.words, "\(route) \(quit)")
                XCTAssertNil(delivery(rig), "\(route) \(quit): the card changed")
                XCTAssertNil(feedback(rig), "\(route) \(quit): the card changed")
                XCTAssertFalse(try logLines().contains { isPastedLine($0) }, "\(route) \(quit)")
            }
        }
    }

    func testAQuitBegunDuringTheWaitEndsACardPaste() async throws {
        let mac = FakeMac()
        let rig = makeRig(mac)
        mac.setDuringTheAsk { $0.beginQuit() }
        XCTAssertTrue(restoreCard(rig.runner))
        let before = rig.runner.card
        startLog()

        let outcome = await rig.runner.pasteSelectedOutcome(versionID: 1, take: rig.runner.currentTake)

        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(mac.posted, [])
        XCTAssertEqual(mac.clipboard, Self.version)
        XCTAssertEqual(rig.runner.card, before)
        XCTAssertTrue(try logLines().contains { $0["event"] as? String == "paste.abandoned" })
    }

    /// The runner the app builds is told about the quit too.
    func testTheAppsOwnCardPasteStopsForAQuit() async throws {
        for quit in Quit.allCases {
            let mac = FakeMac()
            let rig = makeRig(mac, ownRunner: true)
            let runner = rig.delegate.rewriteForTesting
            XCTAssertTrue(restoreCard(runner))
            let before = runner.card
            Self.begin(quit, rig.delegate)

            let outcome = await runner.pasteSelectedOutcome(versionID: 1, take: runner.currentTake)

            XCTAssertEqual(outcome, .ignored, "\(quit)")
            XCTAssertEqual(runner.card, before, "\(quit)")
            XCTAssertEqual(mac.clipboard, Self.version, "\(quit)")
            XCTAssertGreaterThan(mac.changesRead, 0, "\(quit): not the delegate's pasteboard")
        }
    }

    // MARK: - Something else copied during the wait

    private static let meanwhile = "a link copied while the words were on their way"

    func testThePasteCarriesTheWordsWhenSomethingElseWasCopiedMeanwhile() async throws {
        for route in Route.allCases {
            for post in [kIOHIDAccessTypeGranted, kIOHIDAccessTypeUnknown] {
                let mac = FakeMac(postAccess: post)
                let rig = makeRig(mac)
                act(during: route, on: rig) { mac.personCopies(Self.meanwhile) }

                await run(route, on: rig)

                let name = "\(route), post access \(post.rawValue)"
                XCTAssertEqual(mac.posted, Self.commandV, name)
                XCTAssertEqual(
                    mac.clipboardAtKeyDown, route == .cardPaste ? Self.version : Self.words, name
                )
            }
        }
    }

    func testWhatWasCopiedMeanwhileSurvivesAPasteThatDoesNotGoOut() async throws {
        for route in [Route.pasteAgain, .shortcut, .autoPaste, .palette] {
            let mac = FakeMac(trusted: false)
            let rig = makeRig(mac)
            act(during: route, on: rig) { mac.personCopies(Self.meanwhile) }

            await run(route, on: rig)

            XCTAssertEqual(mac.posted, [], "\(route)")
            XCTAssertEqual(mac.clipboard, Self.meanwhile, "\(route)")
        }
        for stop in CardStop.allCases {
            let mac = FakeMac(trusted: stop.trusted)
            let rig = makeRig(mac)
            arrange(stop, rig)
            act(during: .cardPaste, on: rig) {
                XCTAssertEqual(mac.clipboard, Self.version, "\(stop): not there from the click")
                mac.personCopies(Self.meanwhile)
                if stop == .quit { mac.beginQuit() }
            }
            XCTAssertTrue(restoreCard(rig.runner))
            startLog()

            let outcome = await rig.runner.pasteSelectedOutcome(versionID: 1, take: rig.runner.currentTake)

            XCTAssertEqual(outcome, stop == .quit ? .ignored : .fallbackCopied, "\(stop)")
            XCTAssertEqual(mac.posted, [], "\(stop)")
            XCTAssertEqual(mac.clipboard, Self.meanwhile, "\(stop)")
            XCTAssertTrue(try logLines().contains { $0["reason"] as? String == stop.rawValue }, "\(stop)")
        }
    }

    /// The card's own Copy is something copied meanwhile too.
    func testAnotherVersionCopiedFromTheCardStaysUnlessAKeyGoesOut() async throws {
        let stops: [CardStop?] = CardStop.allCases + [nil]
        for stop in stops {
            let name = stop?.rawValue ?? "pasted"
            let mac = FakeMac(trusted: stop?.trusted ?? true)
            let rig = makeRig(mac)
            if let stop { arrange(stop, rig) }
            let runner = rig.runner
            act(during: .cardPaste, on: rig) {
                runner.select(versionID: 3)
                XCTAssertTrue(runner.copySelected(versionID: 3, take: runner.currentTake), name)
                if stop == .quit { mac.beginQuit() }
            }
            let texts = [Self.version, "The second version.", "The third version."]
            XCTAssertTrue(runner.restore(
                original: Self.words,
                saved: RewriteSnapshot(
                    versions: texts.enumerated().map { index, text in
                        RewriteVersion(
                            id: index + 1, origin: .style("concise"), title: "Concise", text: text
                        )
                    },
                    selectedVersionID: 2
                ),
                configuration: .default
            ))

            _ = await runner.pasteSelectedOutcome(versionID: 2, take: runner.currentTake)

            if stop == nil {
                XCTAssertEqual(mac.posted, Self.commandV, name)
                XCTAssertEqual(mac.clipboardAtKeyDown, texts[1], name)
            } else {
                XCTAssertEqual(mac.posted, [], name)
                XCTAssertEqual(mac.clipboard, texts[2], name)
            }
        }
    }

    // MARK: - Support

    /// What the card's Paste can end on without posting a key, by the reason it
    /// logs.
    private enum CardStop: String, CaseIterable {
        case accessibilityMissing = "accessibility_missing"
        case noFrontmostApp = "no_frontmost_app"
        case dotFrontmost = "dot_frontmost"
        case focusedSecure = "focused_secure"
        case focusInOtherApp = "focus_in_other_app"
        case quit = "quitting"

        var trusted: Bool { self != .accessibilityMissing }
    }

    private func arrange(_ stop: CardStop, _ rig: Rig) {
        switch stop {
        case .accessibilityMissing, .quit:
            break
        case .noFrontmostApp:
            rig.mac.loseTheFrontmostApp()
        case .dotFrontmost:
            rig.mac.switchTo(
                FrontmostApp(processIdentifier: 1_000_000, bundleIdentifier: "com.example.dot")
            )
        case .focusedSecure:
            rig.fields.elementOwner = FocusedElementOwner(processIdentifier: 42, isSecure: true)
        case .focusInOtherApp:
            rig.fields.elementOwner = FocusedElementOwner(processIdentifier: 43, isSecure: false)
        }
    }

    private func restoreCard(_ runner: RewriteRunner) -> Bool {
        runner.restore(
            original: Self.words,
            saved: RewriteSnapshot(
                versions: [RewriteVersion(
                    id: 1, origin: .style("concise"), title: "Concise", text: Self.version
                )],
                selectedVersionID: 1
            ),
            configuration: .default
        )
    }

    private func asksForAccess(_ route: Route) -> Bool {
        route == .autoPaste || route == .palette
    }

    private func assertCopiedInstead(
        _ route: Route,
        _ rig: Rig,
        reason: String,
        access: (trusted: Bool, post: Bool)
    ) throws {
        let text = route == .cardPaste ? Self.version : Self.words
        XCTAssertEqual(rig.mac.clipboard, text, "\(route): the words are not on the clipboard")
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
        XCTAssertEqual(named.first?["ax_trusted"] as? Bool, access.trusted, "\(route)")
        XCTAssertEqual(named.first?["post_access"] as? Bool, access.post, "\(route)")
        for line in lines {
            XCTAssertFalse("\(line)".contains(text), "\(route): a log line carries the words")
        }
    }

    private func assertPasted(_ route: Route, _ rig: Rig) throws {
        let mac = rig.mac
        XCTAssertEqual(mac.posted, Self.commandV, "\(route)")
        XCTAssertEqual(mac.promptsShown, 0, "\(route)")
        XCTAssertEqual(mac.accessAsks, 1, "\(route)")
        XCTAssertEqual(mac.readsOnTheMainThread, [false, false], "\(route)")
        XCTAssertEqual(mac.writes, [route == .cardPaste ? Self.version : Self.words], "\(route)")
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

    private func shownWords(_ rig: Rig) -> String? {
        guard case .transcript(let words, _, _, _) = rig.hud.debugModel.mode else { return nil }
        return words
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

    private func makeRig(_ mac: FakeMac, autoPaste: Bool = true, ownRunner: Bool = false) -> Rig {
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
        let fields = FakeTextFieldAccess(document: "")
        fields.hasFocusedField = false
        let hud = HUD(offscreen: true)
        huds.append(hud)
        let runner = RewriteRunner(
            factory: RewriteFactorySpy(provider: RewriteStreamSpy(deltas: [])),
            textFields: fields,
            copy: { mac.write($0) },
            clipboardChanges: { system.clipboardChanges() },
            sendPasteCommand: { await Paste.pasteCommandAsync(system, access: $0) },
            askAccess: { await system.access() },
            isQuitting: { mac.quitBegun },
            bundleIdentifier: { _ in "com.apple.mail" },
            frontmost: { mac.frontmost?.processIdentifier },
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
            copyToClipboard: { mac.write($0) }
        )
        delegate.suppressMenuRefreshForTesting(true)
        delegate.pasteSystem = system
        if !ownRunner { delegate.setRewriteRunnerForTesting(runner) }
        delegate.installHUDActions()
        return Rig(delegate: delegate, hud: hud, runner: runner, mac: mac, fields: fields)
    }

    /// Each route writes its own log, so one route's lines cannot satisfy another.
    private func startLog() {
        let url = directory.appendingPathComponent("\(UUID().uuidString).jsonl")
        XCTAssertTrue(Log.shared.openFile(at: url))
    }

    private func trigger(_ route: Route, on rig: Rig) {
        switch route {
        case .cardPaste:
            rig.hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:05")
            XCTAssertTrue(restoreCard(rig.runner))
            rig.hud.actions.pasteVersion?(1, rig.runner.currentTake, Self.version)
        case .pasteAgain:
            rig.hud.actions.paste?()
        case .shortcut:
            rig.delegate.hotkeyFired(GlobalHotkeyManager.pasteIdentifier)
        case .autoPaste:
            rig.delegate.setFrontmostAtPressForTesting(Self.mail)
            rig.delegate.debugHandleTranscriptForTesting(Self.words)
        case .palette:
            rig.delegate.insertFromPaletteForTesting(Self.words)
        }
    }

    /// Takes the route and waits for the card or the log to say how it ended.
    private func run(_ route: Route, on rig: Rig) async {
        startLog()
        trigger(route, on: rig)
        await waitForTheEnd(route, on: rig)
    }

    /// As ``run(_:on:)``, for a rig whose card may still say how the last run
    /// ended.
    private func finish(_ route: Route, on rig: Rig) async {
        startLog()
        trigger(route, on: rig)
        await waitForTheEnd(route, on: rig, byTheLog: true)
    }

    /// The card says how a paste button or the Paste key ended. `byTheLog` is
    /// for a test where the card may say nothing, or something older.
    private func waitForTheEnd(_ route: Route, on rig: Rig, byTheLog: Bool = false) async {
        await waitUntil("\(route) ended") {
            let lines = self.events((try? self.logLines()) ?? [])
            return switch route {
            case .cardPaste:
                byTheLog
                    ? lines.contains { $0 == "rewrite.version.pastedByCommand" || $0 == "rewrite.paste.fallback" }
                    : self.feedback(rig) != nil
            case .pasteAgain, .shortcut:
                byTheLog
                    ? lines.contains { $0.hasPrefix("transcript.paste") }
                    : self.feedback(rig) != nil
            case .autoPaste:
                lines.contains("rewrite.offered")
            case .palette:
                lines.contains { $0.hasPrefix("palette.inserted") }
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
