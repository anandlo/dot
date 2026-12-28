import AppKit
import Combine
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

    /// When the key-down count rises for a key that was posted.
    enum Counting {
        case never
        case onRequest
        case after(Duration)
    }

    private let lock = NSLock()
    /// Keeps a watch from ending while a test acts on the card.
    private let gate = NSCondition()
    private var held = false
    private var trusted: Bool
    /// `nil` leaves the app's own window in place.
    private let window: Duration?
    private var counting: Counting
    private var count: UInt32 = 0
    private var uncounted: UInt32 = 0
    private var postedAt: ContinuousClock.Instant?
    private var keys: [Key] = []
    private var reads = 0
    private var requests = 0
    private var pasteboard: [String] = []
    private var changes = 0
    private var pasteboardAtKeyDown: String?
    private var dotsWrites: [String] = []

    init(trusted: Bool = true, counting: Counting = .never, window: Duration? = .milliseconds(20)) {
        self.trusted = trusted
        self.counting = counting
        self.window = window
    }

    var posted: [Key] { locked { keys } }
    var countReads: Int { locked { reads } }
    var promptsShown: Int { locked { requests } }
    var clipboard: String? { locked { pasteboard.last } }
    var clipboardAtKeyDown: String? { locked { pasteboardAtKeyDown } }
    var writes: [String] { locked { dotsWrites } }

    /// Accessibility reads no from here on.
    func revoke() {
        locked { trusted = false }
    }

    func countTheKeyDown() {
        locked { counting = .after(.zero) }
    }

    /// Stops the watch's next read of the count, so that it cannot end until
    /// `release` is called.
    func holdTheWatch() {
        gate.withLock { held = true }
    }

    func release() {
        gate.withLock {
            held = false
            gate.broadcast()
        }
    }

    func write(_ text: String) {
        locked {
            dotsWrites.append(text)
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

    var system: Paste.System {
        var system = Paste.System()
        system.trusted = { [self] in locked { trusted } }
        system.keyDowns = { [self] in
            // The read ahead of the key is made on the main thread.
            if !Thread.isMainThread {
                gate.withLock { while held { gate.wait() } }
            }
            return locked {
                reads += 1
                if case .after(let delay) = counting, let postedAt,
                   postedAt.duration(to: .now) >= delay {
                    count += uncounted
                    uncounted = 0
                }
                return count
            }
        }
        if let window { system.countWindow = window }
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
                    postedAt = .now
                    pasteboardAtKeyDown = pasteboard.last
                }
            }
        }
        system.askForAccess = { [self] in locked { requests += 1 } }
        system.frontmost = { RefusedPasteTests.mail }
        system.clipboardChanges = { [self] in locked { changes } }
        return system
    }

    private func locked<Value>(_ work: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }
}

/// A rewrite whose question about the key stays open until Not Now.
@MainActor
private final class AskingFactory: RewriteProviderFactory {
    private var question: CheckedContinuation<Void, Never>?
    private let rest = RewriteFactorySpy(provider: RewriteStreamSpy(deltas: []))

    var isAsking: Bool { question != nil }
    var assistant: AssistantConfiguration { rest.assistant }
    func hasKey() -> Bool { rest.hasKey() }
    func model() -> String { rest.model() }

    func makeProvider(temperature: Double) async throws -> any ChatProvider {
        await withCheckedContinuation { question = $0 }
        throw RewriteAccessDeferredError.deferred
    }

    func notNow() {
        question?.resume()
        question = nil
    }
}

/// Every outcome the paste button has shown. The card clears each after a
/// moment, so a test that looks late would miss it.
@MainActor
private final class Shown {
    private(set) var outcomes: [HUDActionOutcome] = []
    private var watch: AnyCancellable?

    init(_ hud: HUD) {
        watch = hud.debugModel.$actionFeedback.sink { [weak self] feedback in
            MainActor.assumeIsolated {
                guard let feedback, feedback.action == .paste else { return }
                self?.outcomes.append(feedback.outcome)
            }
        }
    }

    func clear() {
        outcomes = []
    }
}

/// A paste is reported at once, and taken back when macOS never counts its key.
@MainActor
final class RefusedPasteTests: XCTestCase {
    nonisolated static let mail = FrontmostApp(processIdentifier: 42, bundleIdentifier: "com.apple.mail")

    private static let words = "please send the agenda before the meeting on friday"
    private static let version = "Please send the agenda before Friday's meeting."
    private static let newer = "the words of a take that came after"
    private static let meanwhile = "a link copied while the words were on their way"
    private static let commandV = [
        FakeMac.Key(code: 9, down: true, command: true),
        FakeMac.Key(code: 9, down: false, command: true),
    ]

    private enum Route: CaseIterable {
        case cardPaste, pasteAgain, shortcut, autoPaste, palette

        /// The log line of a paste of this route that is taken back.
        var refusal: String {
            switch self {
            case .cardPaste: "rewrite.paste.fallback"
            case .pasteAgain, .shortcut: "transcript.paste.again.refused"
            case .autoPaste: "autopaste.refused"
            case .palette: "palette.inserted.refused"
            }
        }

        /// Whether the route asks for Accessibility when it finds it missing.
        var asks: Bool { self == .autoPaste || self == .palette }
    }

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let runner: RewriteRunner
        let mac: FakeMac
        /// Holds the microphone of a take in its opening.
        let microphone: DispatchSemaphore
        let shown: Shown
    }

    /// What of a rig has to be gone once its test is over.
    private struct Remains {
        weak var delegate: AppDelegate?
        weak var hud: HUD?
        weak var runner: RewriteRunner?
        /// The runner the delegate used, the app's own in one test.
        weak var used: RewriteRunner?

        var isGone: Bool { delegate == nil && hud == nil && runner == nil && used == nil }
    }

    private var directory: URL!
    private var previousLogURL: URL?
    private var rigs: [Rig] = []
    private var closed: [Remains] = []

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        // No test here is about motion, and animations take the main thread.
        DotMotion.reducesMotionOverride = true
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-refused-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        previousLogURL = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent(Log.fileName)))
    }

    override func tearDown() async throws {
        for rig in rigs {
            await close(rig)
        }
        await assertReleased(closed)
        closed = []
        DotMotion.reducesMotionOverride = nil
        Log.shared.flush()
        if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    /// Ends a rig as soon as its case is over, so that the cases after it do
    /// not share the main thread with its card.
    private func close(_ rig: Rig) async {
        rig.mac.release()
        await rig.delegate.pasteCheck?.value
        rig.delegate.beginQuit()
        rig.microphone.signal()
        rig.hud.hide()
        closed.append(Remains(
            delegate: rig.delegate, hud: rig.hud, runner: rig.runner,
            used: rig.delegate.rewriteForTesting
        ))
        rigs.removeAll { $0.delegate === rig.delegate }
    }

    /// Nothing a test built outlives it, into the suites that run after in the
    /// same process.
    private func assertReleased(_ remains: [Remains]) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while remains.contains(where: { !$0.isGone }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        for (index, rig) in remains.enumerated() {
            XCTAssertNil(rig.delegate, "rig \(index): the delegate is still held")
            XCTAssertNil(rig.hud, "rig \(index): the HUD is still held")
            XCTAssertNil(rig.runner, "rig \(index): the runner is still held")
            XCTAssertNil(rig.used, "rig \(index): the delegate's runner is still held")
        }
    }

    // MARK: - The routes

    func testEveryRouteReportsPastedAtOnceAndKeepsItWhenTheKeyIsCounted() async throws {
        for route in Route.allCases {
            let mac = FakeMac(counting: .onRequest, window: .seconds(10))
            let rig = makeRig(mac)

            await paste(route, on: rig)
            XCTAssertEqual(try countLines().count, 0, "\(route): the report waited for the count")
            let card = rig.runner.card
            let mode = rig.hud.debugModel.mode
            mac.countTheKeyDown()
            await theCheck(rig)

            XCTAssertEqual(mac.posted, Self.commandV, "\(route)")
            XCTAssertEqual(mac.writes, [route == .cardPaste ? Self.version : Self.words], "\(route)")
            XCTAssertEqual(rig.runner.card, card, "\(route)")
            XCTAssertEqual(rig.hud.debugModel.mode, mode, "\(route)")
            XCTAssertNotEqual(feedback(rig), .fallbackCopied, "\(route)")
            XCTAssertEqual(mac.promptsShown, 0, "\(route)")
            XCTAssertFalse(try logLines().contains { $0["reason"] != nil }, "\(route)")
            await waitUntil("\(route) counted") { ((try? self.countLines()) ?? []).count == 1 }
            XCTAssertEqual(try countLines().first?["counted"] as? Bool, true, "\(route)")
            await close(rig)
        }
    }

    func testEveryRouteTakesBackAPasteWhoseKeyIsNotCounted() async throws {
        // A card Paste is on a card with versions by its nature.
        for route in Route.allCases {
          for chips in [true, false] where chips || route != .cardPaste {
            let mac = FakeMac()
            let rig = makeRig(mac, chips: chips)
            let name = "\(route), chips \(chips)"

            mac.holdTheWatch()
            await paste(route, on: rig)
            rig.hud.debugPointer(inside: false)
            rig.hud.debugAdvanceDwell(by: 2)
            let remaining = try XCTUnwrap(rig.hud.debugDwellRemaining, "\(route)")
            let size = rig.hud.debugModel.cardSize
            mac.release()
            await theCheck(rig)

            await waitUntil("\(name) taken back") { self.feedback(rig) == .fallbackCopied }
            if route == .cardPaste {
                XCTAssertEqual(rig.runner.card?.phase, .copied(versionID: 1))
                XCTAssertEqual(rig.runner.card?.note, RewriteCard.pasteFailedNote)
                XCTAssertNil(rig.runner.card?.deliveryDestination)
            } else {
                XCTAssertEqual(delivery(rig), .copied, name)
                XCTAssertNil(destination(rig), name)
                XCTAssertEqual(rig.hud.debugModel.cardSize, size, "\(name): the card was resized")
            }
            // The dwell a copied card gets, from the start.
            let dwell = chips ? HUDDwell.rewriteSeconds : HUDDwell.defaultSeconds
            XCTAssertGreaterThan(dwell - 1, remaining, "\(name): nothing to tell a new dwell by")
            XCTAssertGreaterThan(
                try XCTUnwrap(rig.hud.debugDwellRemaining), dwell - 1, "\(name): no new dwell"
            )
            XCTAssertEqual(mac.clipboard, route == .cardPaste ? Self.version : Self.words, name)
            XCTAssertEqual(mac.writes.count, 1, name)
            let lines = try logLines()
            let refusal = lines.filter { $0["reason"] as? String == "post_refused" }
            XCTAssertEqual(refusal.compactMap { $0["event"] as? String }, [route.refusal], name)
            XCTAssertNil(refusal.first?["card_changed"], name)
            XCTAssertNotEqual(refusal.first?["corrected"] as? Bool, false, name)
            XCTAssertEqual(mac.promptsShown, 0, "\(name): asked while Accessibility reads yes")
            XCTAssertEqual(try countLines().count, 1, name)
            XCTAssertEqual(try countLines().first?["counted"] as? Bool, false, name)
            for line in lines {
                XCTAssertFalse("\(line)".contains(Self.words), "\(name): a log line carries the words")
            }
            await close(rig)
          }
        }
    }

    func testACountLateButInsideTheWindowLeavesEveryRouteAsPasted() async throws {
        for route in Route.allCases {
            try await assertPastedStays(route, counted: 100, window: .seconds(2))
        }
    }

    /// The window here is the app's own, which a count later than a second has
    /// to fit in.
    func testTheAppsOwnWindowAdmitsACountAfterMoreThanASecond() async throws {
        try await assertPastedStays(.pasteAgain, counted: 1200, window: nil)
    }

    private func assertPastedStays(
        _ route: Route, counted milliseconds: Int, window: Duration?
    ) async throws {
        let mac = FakeMac(counting: .after(.milliseconds(milliseconds)), window: window)
        let rig = makeRig(mac)

        await paste(route, on: rig)
        let card = rig.runner.card
        let mode = rig.hud.debugModel.mode
        await theCheck(rig)

        XCTAssertEqual(rig.runner.card, card, "\(route)")
        XCTAssertEqual(rig.hud.debugModel.mode, mode, "\(route)")
        XCTAssertFalse(try logLines().contains { $0["reason"] != nil }, "\(route)")
        await waitUntil("\(route) counted") { ((try? self.countLines()) ?? []).count == 1 }
        XCTAssertEqual(try countLines().first?["counted"] as? Bool, true, "\(route)")
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(countLines().first?["ms"] as? Int), milliseconds, "\(route)"
        )
        await close(rig)
    }

    /// The card of a paste can leave after the shortest dwell, and the verdict
    /// has to reach it first.
    func testTheWatchEndsBeforeTheShortestDwell() {
        XCTAssertLessThan(Paste.System().countWindow, .seconds(HUDDwell.minimumSeconds))
    }

    private enum Move: CaseIterable {
        case newerCard, closed, recording, rewriting, anotherVersion, quitPending, terminating
    }

    func testOnlyTheCardOfThatPasteIsWrittenOn() async throws {
        for route in Route.allCases {
            var shared: Rig?
            for move in Move.allCases {
                // A card that shows the transcript needs saved versions to have
                // another one to select, and a recording cannot be undone in a
                // moment. The other moves are undone on one rig for the route.
                let saved = move == .anotherVersion && route != .cardPaste
                let alone = saved || move == .recording
                let rig = alone ? makeRig(FakeMac(), saved: saved) : shared ?? makeRig(FakeMac())
                if !alone { shared = rig }
                let mac = rig.mac
                let name = "\(route) \(move)"

                mac.holdTheWatch()
                await paste(route, on: rig)
                make(move, on: rig)
                let card = rig.runner.card
                let mode = rig.hud.debugModel.mode
                let visible = rig.hud.isVisible
                let remaining = rig.hud.debugDwellRemaining
                mac.release()
                await theCheck(rig)

                await waitUntil("\(name) logged") {
                    ((try? self.logLines()) ?? []).contains { $0["reason"] as? String == "post_refused" }
                }
                // The version on screen and a running stream stay as they were.
                XCTAssertEqual(rig.runner.card, card, name)
                // In the same take the words under the header are still those of
                // the refused paste, so they are a copy from here on.
                if route != .cardPaste, move == .rewriting || move == .anotherVersion {
                    XCTAssertEqual(delivery(rig), .copied, name)
                    XCTAssertNil(destination(rig), name)
                } else {
                    XCTAssertEqual(rig.hud.debugModel.mode, mode, name)
                }
                if let remaining, let now = rig.hud.debugDwellRemaining {
                    XCTAssertLessThanOrEqual(now, remaining, "\(name): the dwell started again")
                }
                XCTAssertEqual(rig.hud.isVisible, visible, name)
                XCTAssertNotEqual(feedback(rig), .fallbackCopied, name)
                let refusal = try logLines().first { $0["reason"] as? String == "post_refused" }
                XCTAssertEqual(refusal?["event"] as? String, route.refusal, name)
                if route == .cardPaste {
                    XCTAssertEqual(refusal?["card_changed"] as? Bool, true, name)
                } else {
                    XCTAssertEqual(refusal?["corrected"] as? Bool, false, name)
                }
                XCTAssertEqual(mac.promptsShown, 0, name)
                if alone { await close(rig) } else { undoMove(on: rig) }
            }
            if let shared { await close(shared) }
        }
    }

    /// The card showed something else when the verdict came: cancelling the
    /// rewrite, or going back to the original, must not read "pasted" again.
    func testACardThatShowedSomethingElseAtTheVerdictNeverReadsPasted() async {
        for route in Route.allCases where route != .cardPaste {
            for move in [Move.rewriting, .anotherVersion] {
                let mac = FakeMac()
                let rig = makeRig(mac, saved: move == .anotherVersion)
                let name = "\(route) \(move)"

                mac.holdTheWatch()
                await paste(route, on: rig)
                XCTAssertEqual(header(rig), "PASTED", name)
                make(move, on: rig)
                mac.release()
                await theCheck(rig)
                if move == .rewriting {
                    rig.runner.cancelStream()
                } else {
                    rig.runner.select(versionID: 0)
                }

                XCTAssertEqual(header(rig), "COPIED", name)
                await close(rig)
            }
        }
    }

    /// A rewrite asked after the card's Paste keeps "pasted" to go back to on
    /// Not Now. The refusal reaches that too, whichever answer comes first.
    func testNotNowDoesNotBringBackARefusedCardPaste() async {
        for answeredFirst in [false, true] {
            let mac = FakeMac()
            let factory = AskingFactory()
            let rig = makeRig(mac, factory: factory)
            let name = "answered first \(answeredFirst)"

            mac.holdTheWatch()
            await paste(.cardPaste, on: rig)
            make(.rewriting, on: rig)
            await waitUntil("\(name): asked") { factory.isAsking }
            if answeredFirst {
                factory.notNow()
                await waitUntil("\(name): back") { rig.runner.card?.isStreaming == false }
            }
            mac.release()
            await theCheck(rig)
            if !answeredFirst {
                factory.notNow()
                await waitUntil("\(name): back") { rig.runner.card?.isStreaming == false }
            }

            XCTAssertEqual(rig.runner.card?.phase, .copied(versionID: 1), name)
            XCTAssertEqual(header(rig), "COPIED", name)
            await close(rig)
        }
    }

    func testARecordPressIsNotHeldByTheWatch() async throws {
        let mac = FakeMac(counting: .onRequest, window: .seconds(10))
        let rig = makeRig(mac)

        await paste(.autoPaste, on: rig)
        rig.delegate.recordPressed(from: .keyboard)

        XCTAssertEqual(rig.delegate.state, .starting)
        mac.countTheKeyDown()
        await theCheck(rig)
    }

    func testWhatIsCopiedAfterAPasteSurvivesItBeingTakenBack() async throws {
        for route in Route.allCases {
            let mac = FakeMac()
            let rig = makeRig(mac)

            mac.holdTheWatch()
            await paste(route, on: rig)
            mac.personCopies(Self.meanwhile)
            mac.release()
            await theCheck(rig)

            await waitUntil("\(route) taken back") { self.feedback(rig) == .fallbackCopied }
            XCTAssertEqual(mac.clipboard, Self.meanwhile, "\(route)")
            await close(rig)
        }
    }

    func testAVersionEditedSinceItsPasteIsCopiedOnceTheEditIsOver() async throws {
        let edited = "Please send the agenda today."
        for (over, copiedMeanwhile, expected) in [
            (true, false, edited), (true, true, Self.meanwhile), (false, false, Self.version),
        ] {
            let mac = FakeMac()
            let rig = makeRig(mac)

            mac.holdTheWatch()
            await paste(.cardPaste, on: rig)
            XCTAssertTrue(rig.runner.beginVersionEdit(versionID: 1))
            XCTAssertTrue(rig.runner.editVersion(edited))
            if over { rig.runner.endVersionEdit() }
            if copiedMeanwhile { mac.personCopies(Self.meanwhile) }
            mac.release()
            await theCheck(rig)

            await waitUntil("taken back") { self.feedback(rig) == .fallbackCopied }
            XCTAssertEqual(mac.clipboard, expected, "over \(over), copied \(copiedMeanwhile)")
            await close(rig)
        }
    }

    // MARK: - Without the permission

    func testNoRoutePostsWithoutAccessibility() async throws {
        for route in Route.allCases {
            let mac = FakeMac(trusted: false)
            let rig = makeRig(mac)

            startLog()
            trigger(route, on: rig)
            await waitUntil("\(route) copied") {
                if route == .cardPaste { return rig.runner.card?.phase == .copied(versionID: 1) }
                return self.delivery(rig) == .copied
                    && (route != .autoPaste
                        || self.events((try? self.logLines()) ?? []).contains("rewrite.offered"))
            }

            XCTAssertEqual(mac.posted, [], "\(route)")
            XCTAssertEqual(mac.clipboard, route == .cardPaste ? Self.version : Self.words, "\(route)")
            XCTAssertEqual(mac.promptsShown, route.asks ? 1 : 0, "\(route)")
            XCTAssertEqual(mac.countReads, 0, "\(route)")
            await close(rig)
        }
    }

    /// Both routes that ask, on one delegate. A paste refused while
    /// Accessibility reads yes asks nothing and uses nothing up.
    func testTheAccessibilityPromptIsShownOnceASessionAndOnlyWhenItReadsNo() async throws {
        let mac = FakeMac(window: .milliseconds(100))
        let rig = makeRig(mac)

        for route in [Route.palette, .autoPaste] {
            await paste(route, on: rig)
            await theCheck(rig)
        }
        XCTAssertEqual(mac.promptsShown, 0)

        mac.revoke()
        for route in [Route.palette, .autoPaste] {
            startLog()
            trigger(route, on: rig)
            await waitUntil("\(route) copied") {
                let lines = self.events((try? self.logLines()) ?? [])
                return route == .palette
                    ? lines.contains("palette.inserted.copiedOnly")
                    : lines.contains("transcript.received")
            }
        }
        XCTAssertEqual(mac.promptsShown, 1)
    }

    func testARefusalAsksWhenAccessibilityHasSinceReadNo() async throws {
        for route in Route.allCases {
            for quitting in [false, true] {
                let mac = FakeMac()
                let rig = makeRig(mac)

                mac.holdTheWatch()
                await paste(route, on: rig)
                mac.revoke()
                if quitting { make(.terminating, on: rig) }
                mac.release()
                await theCheck(rig)

                XCTAssertEqual(
                    mac.promptsShown, route.asks && !quitting ? 1 : 0, "\(route), quitting \(quitting)"
                )
                await close(rig)
            }
        }
    }

    // MARK: - The palette's wait before its key

    /// Acts while the app the palette covered is coming back to the front. The
    /// main queue runs in order: the palette's task reaches its wait first, and
    /// `work` runs before anything the end of that wait puts on the queue.
    private func paletteWaits(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { work() }
        }
    }

    func testAQuitDuringThePalettesWaitPostsNoKey() async throws {
        for move in [Move.quitPending, .terminating] {
            let mac = FakeMac()
            let rig = makeRig(mac)
            startLog()

            trigger(.palette, on: rig)
            paletteWaits { self.make(move, on: rig) }
            await waitUntil("\(move) abandoned") {
                self.events((try? self.logLines()) ?? []).contains("paste.abandoned")
            }

            XCTAssertEqual(mac.posted, [], "\(move)")
            XCTAssertNil(delivery(rig), "\(move)")
            await close(rig)
        }
    }

    func testThePaletteCarriesItsWordsWhenSomethingElseWasCopiedDuringItsWait() async throws {
        let mac = FakeMac(counting: .after(.zero))
        let rig = makeRig(mac)

        startLog()
        trigger(.palette, on: rig)
        paletteWaits { mac.personCopies(Self.meanwhile) }
        await waitUntil("inserted") { self.delivery(rig) == .pasted }

        XCTAssertEqual(mac.clipboardAtKeyDown, Self.words)
        await theCheck(rig)
    }

    // MARK: - The card's Paste

    /// The take is replaced while the key is on its way, by one with a version
    /// of the same number.
    func testATakeReplacedDuringTheSendIsNotWrittenOn() async {
        for sends in [true, false] {
            var replaced: RewriteCard?
            var runner: RewriteRunner!
            runner = RewriteRunner(
                factory: RewriteFactorySpy(provider: RewriteStreamSpy(deltas: [])),
                textFields: FakeTextFieldAccess(document: ""),
                copy: { _ in },
                sendPasteCommand: {
                    XCTAssertTrue(self.restoreCard(runner))
                    replaced = runner.card
                    return sends
                },
                accessibilityGranted: { true },
                frontmost: { 42 },
                ownProcessIdentifier: 1_000_000,
                ownBundleIdentifier: "com.example.dot"
            )
            XCTAssertTrue(restoreCard(runner))

            _ = await runner.pasteSelectedOutcome(versionID: 1, take: runner.currentTake)

            XCTAssertNotNil(replaced)
            XCTAssertEqual(runner.card, replaced, "sends \(sends)")
        }
    }

    func testTheAppsOwnCardPasteWatchesTheKeyItSends() async {
        let mac = FakeMac()
        let rig = makeRig(mac, ownRunner: true)
        let runner = rig.delegate.rewriteForTesting
        XCTAssertTrue(restoreCard(runner))

        // Under XCTest the app's own command posts nothing and says it failed.
        _ = await runner.pasteSelectedOutcome(versionID: 1, take: runner.currentTake)

        XCTAssertGreaterThan(mac.countReads, 0, "the count was not read before the send")
    }

    // MARK: - Support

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

    private func make(_ move: Move, on rig: Rig) {
        switch move {
        case .newerCard:
            rig.delegate.showRememberedTranscript(Self.newer, delivery: .pasted)
        case .closed:
            rig.hud.hide()
        case .recording:
            rig.delegate.recordPressed(from: .keyboard)
            XCTAssertEqual(rig.delegate.state, .starting)
        case .rewriting:
            var configuration = RewriteConfiguration.default
            configuration.enabled = true
            rig.runner.choose(.concise, configuration: configuration)
            XCTAssertEqual(rig.runner.card?.isStreaming, true)
        case .anotherVersion:
            rig.runner.select(versionID: rig.runner.card?.selectedVersionID == 0 ? 1 : 0)
            XCTAssertNotNil(rig.runner.card)
        case .quitPending:
            rig.delegate.setQuitPendingForTesting(true)
        case .terminating:
            rig.delegate.setTerminatingForTesting(true)
        }
    }

    /// Takes back what `make` did to a rig that another move is made on.
    private func undoMove(on rig: Rig) {
        rig.runner.cancelStream()
        rig.delegate.setQuitPendingForTesting(false)
        rig.delegate.setTerminatingForTesting(false)
    }

    private func makeRunner(
        _ mac: FakeMac,
        textFields: FakeTextFieldAccess,
        factory: (any RewriteProviderFactory)?
    ) -> RewriteRunner {
        let system = mac.system
        return RewriteRunner(
            factory: factory
                ?? RewriteFactorySpy(provider: RewriteStreamSpy(deltas: [], holdsOpen: true)),
            textFields: textFields,
            copy: { mac.write($0) },
            sendPasteCommand: { await Paste.pasteCommandAsync(system) },
            accessibilityGranted: { system.trusted() },
            watchKeyDown: { Paste.keyDownWatch(system) },
            bundleIdentifier: { _ in "com.apple.mail" },
            frontmost: { system.frontmost()?.processIdentifier },
            ownProcessIdentifier: 1_000_000,
            ownBundleIdentifier: "com.example.dot",
            applicationName: { _ in "Mail" }
        )
    }

    private func makeRig(
        _ mac: FakeMac,
        chips: Bool = true,
        ownRunner: Bool = false,
        saved: Bool = false,
        factory: (any RewriteProviderFactory)? = nil
    ) -> Rig {
        let historyURL = directory.appendingPathComponent("history-\(UUID().uuidString).json")
        let versions = RewriteSnapshot(
            versions: [RewriteVersion(
                id: 1, origin: .style("concise"), title: "Concise", text: Self.version
            )],
            selectedVersionID: 0
        )
        HistoryStore.saveEntries(
            [HistoryStore.Entry(text: Self.words, addedAt: Date(), rewrite: saved ? versions : nil)],
            to: historyURL,
            limit: 10
        )
        var config = DotConfig.default
        config.autoPaste = true
        config.outputGrammarEnabled = false
        config.provider = ProviderIdentifier.apple
        config.assistant.rewrite.enabled = chips
        let fields = FakeTextFieldAccess(document: "")
        fields.hasFocusedField = false
        let hud = HUD(offscreen: true)
        let microphone = DispatchSemaphore(value: 0)
        let engine = SimpleCaptureEngine()
        engine.holdNextStart(on: microphone)
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(environment: Recorder.Environment(
                makeEngine: { engine },
                isAuthorized: { true },
                deliver: { MainThreadTick.run($0) }
            )),
            historyURL: historyURL,
            readsStoredConfiguration: false,
            configuration: config,
            textFields: fields,
            copyToClipboard: { mac.write($0) }
        )
        delegate.microphoneAccess = AppDelegate.MicrophoneAccess(
            status: { .authorized }, request: { true }
        )
        delegate.suppressMenuRefreshForTesting(true)
        delegate.pasteSystem = mac.system
        let runner = makeRunner(mac, textFields: fields, factory: factory)
        if !ownRunner { delegate.setRewriteRunnerForTesting(runner) }
        delegate.installHUDActions()
        let rig = Rig(
            delegate: delegate, hud: hud, runner: runner, mac: mac,
            microphone: microphone, shown: Shown(hud)
        )
        rigs.append(rig)
        return rig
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

    /// Takes the route and waits for the card to say "pasted".
    private func paste(_ route: Route, on rig: Rig) async {
        // A rig that has pasted before still shows it.
        let earlier = rig.delegate.pasteCheck
        rig.shown.clear()
        startLog()
        trigger(route, on: rig)
        await waitUntil("\(route) reported") {
            guard rig.delegate.pasteCheck != earlier else { return false }
            return switch route {
            case .cardPaste:
                self.feedback(rig) == .pasted && rig.runner.card?.phase == .applied(versionID: 1)
            case .pasteAgain, .shortcut:
                self.feedback(rig) == .pasted && self.delivery(rig) == .pasted
            case .autoPaste:
                self.delivery(rig) == .pasted
                    && self.events((try? self.logLines()) ?? []).contains("transcript.received")
            case .palette:
                self.delivery(rig) == .pasted
            }
        }
    }

    /// Waits until the watch of the latest paste has ended and been acted on.
    private func theCheck(_ rig: Rig) async {
        await rig.delegate.pasteCheck?.value
    }

    /// The title the card's header draws.
    private func header(_ rig: Rig) -> String? {
        guard case .transcript(_, let delivery, _, let destination) = rig.hud.debugModel.mode
        else { return nil }
        guard let card = rig.hud.debugModel.rewrite else {
            return HUDHeader.title(delivery: delivery, destination: destination)
        }
        return HUDHeader.title(for: card, delivery: delivery, destination: destination)
    }

    private func countLines() throws -> [[String: Any]] {
        try logLines().filter { $0["event"] as? String == "paste.counted" }
    }

    private func delivery(_ rig: Rig) -> HUDDelivery? {
        guard case .transcript(_, let delivery, _, _) = rig.hud.debugModel.mode else { return nil }
        return delivery
    }

    private func destination(_ rig: Rig) -> String? {
        guard case .transcript(_, _, _, let destination) = rig.hud.debugModel.mode else { return nil }
        return destination
    }

    /// The latest outcome the paste button showed, still up or not.
    private func feedback(_ rig: Rig) -> HUDActionOutcome? {
        rig.shown.outcomes.last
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
