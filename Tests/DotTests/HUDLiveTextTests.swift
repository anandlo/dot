import AppKit
import CoreText
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// The live text while a take goes on: words that have been read stay where
/// they were read, a new line moves in instead of jumping, and a long take
/// costs no more to update than a short one.
@MainActor
final class HUDLiveTextTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        XCTAssertTrue(FontFixture.register(), "the card's face must be registered to break lines as the card does")
        _ = NSApplication.shared
    }

    private static let width = HUDState.liveWidth - HUDTheme.padding * 2
    private static let height = HUDState.liveHeight - HUDState.headerHeight

    private static let paragraph = """
        Hey Priya, so the Q3 numbers are in the shared folder now. Can we maybe go through them before stand up \
        tomorrow? I would like to check the two rows for the northern region, because they look lower than I \
        expected, and I would rather ask now than after the review. Thanks a lot, and see you there, with coffee. \
        The second sheet has the same columns for the southern region, and the totals at the bottom add up to \
        what finance sent on Monday, so I think only the northern rows need another look before we send it on.
        """

    // MARK: - Words that stay

    /// Every word that arrives leaves the finished lines as they were.
    func testWordsAlreadyReadStayOnTheirLineWhileMoreArrive() {
        var lines = Self.lines()
        var shown: [String] = []
        var text = ""
        for word in Self.paragraph.split(separator: " ") {
            text += text.isEmpty ? String(word) : " \(word)"
            lines.update(text)
            let now = Self.all(lines)
            let finished = max(0, shown.count - 1)
            XCTAssertEqual(Array(now.prefix(finished)), Array(shown.prefix(finished)), "after \"\(word)\"")
            shown = now
        }
        XCTAssertGreaterThan(shown.count, 4, "the paragraph did not wrap often enough to prove anything")
        XCTAssertEqual(shown.joined(separator: " "), text)
    }

    /// The engine punctuates a phrase it has confirmed, far above the two
    /// lines on screen: the words on screen do not move.
    func testCommasAddedFarAboveMoveNoWordOnScreen() {
        var lines = Self.lines()
        lines.update(Self.paragraph)
        let before = Self.all(lines)
        let confirmed = Self.paragraph.range(of: "Thanks")!.lowerBound
        let punctuated = Self.paragraph[..<confirmed].replacingOccurrences(of: " ", with: ", ")
            + Self.paragraph[confirmed...]
        var fresh = Self.lines()
        fresh.update(punctuated)
        XCTAssertNotEqual(
            Array(Self.all(fresh).suffix(3)), Array(before.suffix(3)),
            "the commas must be enough to move the lines of the text broken afresh"
        )
        lines.update(punctuated)
        XCTAssertEqual(Array(Self.all(lines).suffix(3)), Array(before.suffix(3)))
    }

    /// A word the engine takes back, or puts in, far above does not pull the
    /// words on screen up or push them down.
    func testAWordRemovedOrAddedFarAboveMovesNoWordOnScreen() {
        for (old, new) in [("Can we maybe go", "Can we go"), ("Can we maybe go", "Can we maybe quickly go")] {
            var lines = Self.lines()
            lines.update(Self.paragraph)
            let before = Self.all(lines)
            lines.update(Self.paragraph.replacingOccurrences(of: old, with: new))
            XCTAssertEqual(Array(Self.all(lines).suffix(3)), Array(before.suffix(3)), new)
        }
    }

    /// A word on screen that grows too long for its line takes the words after
    /// it down, and the lines above keep theirs.
    func testALineThatNoLongerFitsIsBrokenAgainFromThereOn() {
        var lines = Self.lines()
        lines.update(Self.paragraph)
        let before = Self.all(lines)
        let target = before[before.count - 2].split(separator: " ")[1]
        let longer = Self.paragraph.replacingOccurrences(
            of: before[before.count - 2], with: before[before.count - 2].replacingOccurrences(
                of: target, with: "\(target)\(String(repeating: "m", count: 30))"
            )
        )
        lines.update(longer)
        let after = Self.all(lines)
        XCTAssertEqual(Array(after.prefix(before.count - 2)), Array(before.prefix(before.count - 2)))
        for line in after {
            XCTAssertLessThanOrEqual(Self.drawnWidth(line), Self.width, line)
        }
        XCTAssertEqual(after.joined(separator: " "), longer)
    }

    // MARK: - Cost

    /// What an added word makes the card measure does not grow with the take.
    func testAWordAddedToALongTakeCostsWhatItCostsInAShortOne() {
        var measured: [Int] = []
        for length in [500, 3000, 8000] {
            var text = Self.paragraph
            while text.count < 8000 { text += " " + Self.paragraph }
            text = String(text.prefix(length))
            var lines = Self.lines()
            lines.update(text)
            var most = 0
            for index in 0 ..< 40 {
                text += " word\(index)"
                lines.update(text)
                most = max(most, lines.measuredLength)
            }
            measured.append(most)
        }
        XCTAssertLessThanOrEqual(measured[1], measured[0] + 100, "3,000 characters")
        XCTAssertLessThanOrEqual(measured[2], measured[0] + 100, "8,000 characters")
        XCTAssertLessThan(measured[0], 400)
    }

    // MARK: - Long runs

    func testAnAddressLongerThanALineBreaksAndKeepsEveryCharacter() {
        let address = "https://example.com/" + String(repeating: "a/very/long/path/", count: 12)
        var lines = Self.lines()
        var text = "See \(address) today."
        lines.update(text)
        XCTAssertGreaterThan(lines.count, 2)
        XCTAssertEqual(Self.all(lines).joined().filter { $0 != " " }, text.filter { $0 != " " })
        for line in Self.all(lines) {
            XCTAssertLessThanOrEqual(Self.drawnWidth(line), Self.width, line)
        }
        text += " And more words after it."
        let before = Self.all(lines)
        lines.update(text)
        XCTAssertEqual(Array(Self.all(lines).prefix(before.count - 1)), Array(before.dropLast()))
    }

    func testTextWrittenWithoutSpacesBreaksAcrossLinesAndKeepsItsLines() {
        var lines = Self.lines()
        var text = String(repeating: "第三季度的数字现在已经放在共享文件夹里了。", count: 10)
        lines.update(text)
        let before = Self.all(lines)
        XCTAssertGreaterThan(before.count, 4, "the change must be far above the lines on screen")
        for line in before {
            XCTAssertLessThanOrEqual(Self.drawnWidth(line), Self.width, line)
        }
        text = "好，" + text
        lines.update(text)
        XCTAssertEqual(Array(Self.all(lines).suffix(2)), Array(before.suffix(2)))
    }

    /// Thai is written without spaces, so a whole phrase is one word to the
    /// lines. A letter put in near its start must not move the letters the
    /// next line starts with.
    func testALetterPutIntoAThaiPhraseLeavesTheNextLineItsWords() {
        let sentence = "สวัสดีครับวันนี้อากาศดีมากเราจะไปประชุมกันที่สำนักงานใหญ่ในตอนบ่ายเพื่อดูตัวเลขของไตรมาสที่สาม"
        let phrase = String(decoding: Array((sentence + sentence).utf16.prefix(100)), as: UTF16.self)
        var lines = Self.lines()
        lines.update(phrase)
        let before = Self.all(lines)
        XCTAssertGreaterThan(before.count, 1)
        var units = Array(phrase.utf16)
        units.insert(contentsOf: "น".utf16, at: 10)
        let edited = String(decoding: units, as: UTF16.self)
        XCTAssertLessThanOrEqual(
            Self.drawnWidth((edited as NSString).substring(to: before[0].utf16.count + 1)), Self.width,
            "the first line must have room for the letter"
        )
        lines.update(edited)
        XCTAssertEqual(Self.all(lines)[1], before[1])
    }

    // MARK: - Any sequence of updates

    /// A seeded stream of the changes an engine makes: words arrive, old words
    /// are replaced, punctuated, removed and split, and some are very long.
    /// After every change the lines hold the text in order, every line that can
    /// be on screen fits it, and lines whose words did not change stay as they
    /// were unless a line above them on screen no longer fits.
    func testAnySequenceOfChangesKeepsEveryWordInOrderAndOnScreenLinesInPlace() {
        let vocabulary = ["a", "the", "numbers", "north", "Priya", "tomorrow,", "review.", "I", "expected",
                          "coffee", "of", "שלום", "مرحبا", "🎉", "第三季度的数字", "Nguyễn",
                          "antidisestablishmentarianism", String(repeating: "x", count: 90)]
        var checked = 0
        // Half the streams leave out what is longer than a line, because
        // `expected` compares whole words and has no answer once one is cut
        // over two lines.
        let short = vocabulary.filter { $0.count < 40 && !$0.hasPrefix("第") }
        for seed in 0 ..< 120 as Range<UInt64> {
            let choice = seed.isMultiple(of: 2) ? vocabulary : short
            var random = Seeded(seed: seed)
            var words: [String] = []
            var previous: [String] = []
            var lines = Self.lines()
            for step in 0 ..< 120 {
                let old = Self.all(lines)
                var changedAt: Int?
                switch Int.random(in: 0 ..< 10, using: &random) {
                case 0 where !words.isEmpty:
                    let index = Int.random(in: 0 ..< words.count, using: &random)
                    words[index] = choice.randomElement(using: &random)!
                    changedAt = index
                case 1 where !words.isEmpty:
                    let index = Int.random(in: 0 ..< words.count, using: &random)
                    words[index] += [",", ".", "?"].randomElement(using: &random)!
                    changedAt = index
                case 2 where words.count > 1:
                    let index = Int.random(in: 0 ..< words.count, using: &random)
                    words.remove(at: index)
                    changedAt = index
                case 3 where !words.isEmpty:
                    let index = Int.random(in: 0 ..< words.count, using: &random)
                    words.insert(choice.randomElement(using: &random)!, at: index)
                    changedAt = index
                default:
                    for _ in 0 ..< Int.random(in: 1 ... 4, using: &random) {
                        words.append(choice.randomElement(using: &random)!)
                    }
                }
                let text = words.joined(separator: " ")
                lines.update(text)
                let now = Self.all(lines)
                let place = "seed \(seed) step \(step)"
                XCTAssertTrue(Self.read(now, asTheWordsOf: text), "\(place): \(now)")
                for line in now.suffix(3) {
                    XCTAssertTrue(
                        Self.drawnWidth(line) <= Self.width + 0.01 || line.count == 1,
                        "\(place): \(line) is \(Self.drawnWidth(line)) wide"
                    )
                }
                var fresh = Self.lines()
                fresh.update(text)
                XCTAssertTrue(Self.read(Self.all(fresh), asTheWordsOf: text), "\(place), broken afresh")
                // An append leaves every finished line as it was, and a change of
                // one word that still fits leaves every other word on its line.
                if changedAt == nil, old.count > 1 {
                    XCTAssertEqual(Array(now.prefix(old.count - 1)), Array(old.dropLast()), place)
                }
                if let changedAt, let expected = Self.expected(old, before: previous, after: words, at: changedAt),
                   expected.allSatisfy({ Self.drawnWidth($0) <= Self.width - 0.5 }) {
                    XCTAssertEqual(now, expected, "\(place): word \(changedAt)")
                    checked += 1
                }
                previous = words
            }
        }
        XCTAssertGreaterThan(checked, 500, "too few changes of one word were held to their lines")
    }

    /// The lines as they should read after the word at `index` was replaced,
    /// removed or put in, with every other word staying where it was. A word
    /// put in at the start of a line joins the line above. `nil` when a word is
    /// split over two lines.
    private static func expected(_ lines: [String], before: [String], after: [String], at index: Int) -> [String]? {
        var held = lines.map { $0.split(separator: " ").map(String.init) }
        guard held.flatMap({ $0 }) == before, !held.isEmpty else { return nil }
        // A word put in or taken out beside its twin cannot be told from it.
        let longer = after.count > before.count ? after : before
        if after.count != before.count,
           (index > 0 && longer[index - 1] == longer[index])
           || (index + 1 < longer.count && longer[index + 1] == longer[index]) {
            return nil
        }
        var line = 0
        var first = 0
        let sought = after.count > before.count ? max(0, index - 1) : index
        while line < held.count - 1, sought >= first + held[line].count {
            first += held[line].count
            line += 1
        }
        if after.count == before.count {
            held[line][index - first] = after[index]
        } else if after.count < before.count {
            held[line].remove(at: index - first)
        } else {
            held[line].insert(after[index], at: index - first)
        }
        return held.filter { !$0.isEmpty }.map { $0.joined(separator: " ") }
    }

    // MARK: - On screen

    /// At rest the text is the pixels it was as one block of text at the bottom
    /// of a scrolling area.
    func testTheTextAtRestLooksAsItDidAsOneBlock() throws {
        let texts = [
            "Send the numbers to Priya before stand up.",
            "Hey Priya, so the Q3 numbers are in the shared folder now. Can we maybe go through them before stand up tomorrow?",
            Self.paragraph,
            "Ångström café naïve façade: Ĥǎlf of the words like Nguyễn and Đặng stack their marks high, gjpqy below them.",
            "に確認できますか。北部の二行が予想より低く見えるので、レビューの後ではなく今聞いておきたいです。",
        ]
        for systemInk in [false, true] {
            for text in texts {
                let now = try Self.picture(HUDLiveTextView(text: text, moves: false), systemInk: systemInk)
                let before = try Self.picture(OneBlock(text: text), systemInk: systemInk)
                let differing = zip(now, before).filter { abs(Int($0) - Int($1)) > 8 }.count
                XCTAssertEqual(differing, 0, "\(systemInk ? "glass" : "black") ink, \(text.prefix(40))")
                XCTAssertGreaterThan(before.filter { $0 > 100 }.count, 500, "nothing was drawn")
            }
        }
    }

    /// A new line slides the text up over a few frames.
    func testANewLineSlidesTheTextUpInsteadOfJumping() throws {
        var shifts = try shiftsAfterANewLine(moves: true)
        XCTAssertEqual(shifts.removeFirst(), 17, "the picture before the change must show the old place")
        XCTAssertTrue(shifts.contains { $0 > 2 && $0 < 15 }, "no frame between the old place and the new: \(shifts)")
        XCTAssertLessThanOrEqual(shifts.max() ?? 99, 18, "the line moved further than one line: \(shifts)")
        XCTAssertEqual(shifts, shifts.sorted(by: >), "a picture showed the line ahead of where it was going")
        XCTAssertEqual(shifts.last, 0)
    }

    /// With reduced motion the new line stands where it belongs at once.
    func testWithReducedMotionANewLineStandsInPlaceAtOnce() throws {
        var shifts = try shiftsAfterANewLine(moves: false)
        XCTAssertEqual(shifts.removeFirst(), 17, "the picture before the change must show the old place")
        XCTAssertEqual(shifts.filter { $0 > 1 && $0 < 16 }, [], "\(shifts)")
        XCTAssertEqual(shifts.last, 0)
    }

    /// The words keep sliding while the main thread is busy elsewhere.
    func testANewLineKeepsSlidingWhileTheAppIsBusy() throws {
        let (first, second) = Self.threeLinesAndFour()
        let size = CGSize(width: HUDState.liveWidth, height: Self.height)
        let words = Words()
        words.text = first
        let window = WindowCapture.show(Host(words: words, moves: true), size: size)
        defer { WindowCapture.hide(window) }
        let camera = Camera(window: CGWindowID(window.windowNumber), size: size)
        // Ten times slower, so that a busy machine cannot miss the slide
        // between the change and its first picture.
        let view = Self.liveText(under: window.contentView)
        view?.subviews.first?.layer?.speed = 0.1

        words.text = second
        WindowCapture.spin(0.02)
        CATransaction.flush()
        camera.start()
        // Nothing runs on the main thread from here until the slide is over.
        Thread.sleep(forTimeInterval: 2.4)
        let pictures = camera.stop()

        // Where the lines end up, seen once the main thread is back.
        WindowCapture.spin(0.5)
        let rest = try XCTUnwrap(WindowCapture.picture(
            of: CGWindowID(window.windowNumber), crop: CGRect(origin: .zero, size: size), windowSize: size
        ))
        try Self.requireContent(rest)
        let shifts = Self.offsets(pictures, rest: rest, height: size.height, upwards: false)
        XCTAssertTrue(shifts.contains { $0 > 2 && $0 < 15 }, "the slide did not move: \(shifts)")
        XCTAssertEqual(shifts, shifts.sorted(by: >), "\(shifts)")
        XCTAssertEqual(shifts.last, 0, "the slide stopped short: \(shifts)")
    }

    /// At every frame of a slide, at 60 and at 120 a second, the lines stand
    /// where the curve puts them, the first frame included; and a second line
    /// during a slide adds its own without a jump.
    func testEveryFrameOfASlideStandsOnItsCurve() throws {
        var texts: [String] = []
        var lines = Self.lines()
        var text = ""
        for word in Self.paragraph.split(separator: " ") {
            let count = lines.count
            text += text.isEmpty ? String(word) : " \(word)"
            lines.update(text)
            if lines.count == count + 1, count >= 3 {
                texts.append(String(text.dropLast(word.count + 1)))
                texts.append(text)
                if texts.count == 4 { break }
            }
        }
        let size = CGSize(width: HUDState.liveWidth, height: Self.height)
        let words = Words()
        words.text = texts[0]
        let window = WindowCapture.show(Host(words: words, moves: true), size: size)
        defer { WindowCapture.hide(window) }
        let view = try XCTUnwrap(Self.liveText(under: window.contentView))
        let layer = try XCTUnwrap(view.subviews.first?.layer)
        // The layer's clock is held still, so every frame can be asked for.
        let start: CFTimeInterval = 100
        layer.speed = 0
        layer.timeOffset = start

        func show(_ text: String) {
            words.text = text
            while view.accessibilityValue() as? String != text {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }
            CATransaction.flush()
        }
        func offset(at time: CFTimeInterval) -> CGFloat {
            layer.timeOffset = start + time
            CATransaction.flush()
            let now = layer.presentation() ?? layer
            return (now.value(forKeyPath: "transform.translation.y") as? CGFloat) ?? 0
        }

        show(texts[1])
        for rate in [60.0, 120.0] {
            for frame in 0 ... Int(0.2 * rate) {
                let time = Double(frame) / rate
                XCTAssertEqual(offset(at: time), 17 * (1 - Self.easeOut(time / 0.18)), accuracy: 0.1,
                               "frame \(frame) at \(Int(rate)) a second")
            }
        }

        layer.timeOffset = start
        layer.removeAllAnimations()
        show(texts[0])
        show(texts[1])
        layer.timeOffset = start + 0.05
        CATransaction.flush()
        show(texts[2])
        show(texts[3])
        for frame in 0 ... 30 {
            let time = 0.05 + Double(frame) / 120
            let first = 17 * (1 - Self.easeOut(time / 0.18))
            let second = 17 * (1 - Self.easeOut((time - 0.05) / 0.18))
            XCTAssertEqual(offset(at: time), first + second, accuracy: 0.1, "frame \(frame) of two slides")
        }
    }

    /// Two lines that arrive together stand in their places at once.
    func testLinesThatArriveTogetherDoNotSlide() throws {
        let words = Words()
        words.text = "Send the numbers."
        let size = CGSize(width: HUDState.liveWidth, height: Self.height)
        let window = WindowCapture.show(Host(words: words, moves: true), size: size)
        defer { WindowCapture.hide(window) }
        let view = try XCTUnwrap(Self.liveText(under: window.contentView))
        words.text = Self.paragraph
        WindowCapture.spin(0.02)
        XCTAssertEqual(view.accessibilityValue() as? String, Self.paragraph)
        XCTAssertEqual(view.subviews.first?.layer?.animationKeys() ?? [], [])
    }

    /// When the take is cleared at the stop, what stood on screen does not
    /// slide back down through the card.
    func testTextTakenAwayDoesNotSlide() throws {
        let shifts = try offsetsAfterTheTextShrinks()
        XCTAssertEqual(shifts.filter { $0 > 1 && $0 < 16 }, [], "\(shifts)")
        XCTAssertEqual(shifts.last, 0)
    }

    /// Stopping changes the card's header and leaves the words' pixels alone,
    /// on the card as the window server draws it.
    func testTheWordsDoNotChangeAPixelAtTheStop() throws {
        for material in [HUDMaterial.black, .glass] {
            let hud = HUD(offscreen: true)
            hud.material = material
            hud.debugSetReduceMotion(false)
            hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
            defer { hud.hide() }
            hud.showRecording(elapsed: "0:00")
            hud.showLiveText(Self.paragraph)
            WindowCapture.spin(1.5)
            func words() throws -> [UInt8] {
                let card = hud.debugCardFrame
                let panel = hud.debugPanel.frame
                let body = CGRect(
                    x: card.minX - panel.minX + HUDTheme.padding,
                    y: panel.maxY - card.maxY + HUDState.headerHeight,
                    width: card.width - HUDTheme.padding * 2,
                    height: Self.height - HUDTheme.liveBottomPadding
                )
                let picture = try XCTUnwrap(WindowCapture.picture(
                    of: CGWindowID(hud.debugPanel.windowNumber), crop: body, windowSize: panel.size
                ))
                try Self.requireContent(picture)
                return picture.data
            }
            let before = try words()
            hud.showTranscribing()
            for moment in [0.02, 0.1, 0.5] {
                WindowCapture.spin(moment)
                let differing = zip(before, try words()).filter { abs(Int($0) - Int($1)) > 8 }.count
                XCTAssertEqual(differing, 0, "\(material), \(moment) s after the last picture")
            }
        }
    }

    /// VoiceOver reads the whole take as one element, not two lines of it.
    func testVoiceOverReadsTheWholeText() {
        AccessibleWords.listen(in: self)
        let window = WindowCapture.show(
            HUDLiveTextView(text: Self.paragraph, moves: false)
                .frame(width: HUDState.liveWidth, height: Self.height),
            size: CGSize(width: HUDState.liveWidth, height: Self.height)
        )
        defer { WindowCapture.hide(window) }
        XCTAssertEqual(Self.spoken(window.contentView as Any), [Self.paragraph])
    }

    // MARK: - Helpers

    /// Every label and value VoiceOver can reach under an element.
    private static func spoken(_ element: Any) -> [String] {
        guard let object = element as? NSObject else { return [] }
        var words: [String] = []
        for key in ["accessibilityLabel", "accessibilityValue"] where object.responds(to: Selector(key)) {
            if let text = object.value(forKey: key) as? String, !text.isEmpty, !words.contains(text) {
                words.append(text)
            }
        }
        if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
           let children = object.value(forKey: "accessibilityChildren") as? [Any] {
            words += children.flatMap(spoken)
        }
        return words
    }

    private static func lines() -> LiveTextLines {
        LiveTextLines(font: HUDTheme.liveNSFont, width: width)
    }

    private static func all(_ lines: LiveTextLines) -> [String] {
        (0 ..< lines.count).map { lines[$0].replacingOccurrences(of: "\u{200E}", with: "")
            .replacingOccurrences(of: "\u{200F}", with: "") }
    }

    /// Whether the lines are the text in order with nothing but space between
    /// one line and the next, and nothing added or lost inside a line.
    private static func read(_ lines: [String], asTheWordsOf text: String) -> Bool {
        var rest = Array(text.utf16)[...]
        for line in lines {
            rest = rest.drop { $0 == 0x20 }
            guard rest.starts(with: line.utf16) else { return false }
            rest = rest.dropFirst(line.utf16.count)
        }
        return rest.allSatisfy { $0 == 0x20 }
    }

    private static func drawnWidth(_ text: String) -> CGFloat {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: HUDTheme.liveNSFont])
        )
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
    }

    private static func picture(_ view: some View, systemInk: Bool) throws -> [UInt8] {
        let size = CGSize(width: HUDState.liveWidth, height: height)
        let window = WindowCapture.show(
            ZStack {
                Color.black
                view.frame(width: size.width, height: size.height)
            }
            .environment(\.colorScheme, .dark)
            .environment(\.hudUsesSystemInk, systemInk),
            size: size
        )
        defer { WindowCapture.hide(window) }
        let picture = try XCTUnwrap(WindowCapture.capture(window))
        try Self.requireContent(picture)
        return picture.data
    }

    private final class Words: ObservableObject {
        @Published var text = ""
    }

    private struct Host: View {
        @ObservedObject var words: Words
        let moves: Bool

        var body: some View {
            ZStack {
                Color.black
                HUDLiveTextView(text: words.text, moves: moves)
            }
            .frame(width: HUDState.liveWidth, height: HUDState.liveHeight - HUDState.headerHeight)
        }
    }

    private static func liveText(under view: NSView?) -> HUDLiveTextNSView? {
        guard let view else { return nil }
        if let found = view as? HUDLiveTextNSView { return found }
        return view.subviews.lazy.compactMap { liveText(under: $0) }.first
    }

    /// The curve of an ease out, control points (0, 0) and (0.58, 1).
    private static func easeOut(_ time: Double) -> Double {
        let x = min(1, max(0, time))
        var low = 0.0
        var high = 1.0
        for _ in 0 ..< 40 {
            let t = (low + high) / 2
            if 3 * (1 - t) * t * t * 0.58 + t * t * t < x { low = t } else { high = t }
        }
        return 3 * (1 - low) * low * low + low * low * low
    }

    private static func requireContent(_ picture: WindowCapture.Pixels) throws {
        if picture.isBlank {
            throw XCTSkip("the window server returned a blank picture: no screen recording right")
        }
    }

    /// Adds a fourth line to three, and reports for each picture taken
    /// afterwards how many points the line that was newest still stands below
    /// the place it ends up in.
    private func shiftsAfterANewLine(moves: Bool) throws -> [Int] {
        let (shorter, longer) = Self.threeLinesAndFour()
        return try shifts(from: shorter, to: longer, moves: moves)
    }

    /// The same two texts the other way round: the block stands one line lower
    /// afterwards, so the old place is one line above.
    private func offsetsAfterTheTextShrinks() throws -> [Int] {
        let (shorter, longer) = Self.threeLinesAndFour()
        return try shifts(from: longer, to: shorter, moves: true, upwards: true)
    }

    private static func threeLinesAndFour() -> (String, String) {
        var lines = Self.lines()
        var text = ""
        var shorter = ""
        for word in Self.paragraph.split(separator: " ") {
            shorter = text
            text += text.isEmpty ? String(word) : " \(word)"
            lines.update(text)
            if lines.count == 4 { break }
        }
        return (shorter, text)
    }

    private func shifts(from first: String, to second: String, moves: Bool, upwards: Bool = false) throws -> [Int] {
        let size = CGSize(width: HUDState.liveWidth, height: Self.height)
        let words = Words()
        words.text = first
        let window = WindowCapture.show(Host(words: words, moves: moves), size: size)
        defer { WindowCapture.hide(window) }
        func picture() throws -> WindowCapture.Pixels {
            let picture = try XCTUnwrap(WindowCapture.picture(
                of: CGWindowID(window.windowNumber), crop: CGRect(origin: .zero, size: size), windowSize: size
            ))
            try Self.requireContent(picture)
            return picture
        }
        let old = try picture()
        words.text = second
        var taken: [WindowCapture.Pixels] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 0.6 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            taken.append(try picture())
        }
        return Self.offsets([old] + taken, rest: try XCTUnwrap(taken.last), height: size.height, upwards: upwards)
    }

    /// How many points each picture's line stands from its place in `rest`.
    private static func offsets(
        _ pictures: [WindowCapture.Pixels], rest: WindowCapture.Pixels, height: CGFloat, upwards: Bool
    ) -> [Int] {
        func rows(_ picture: WindowCapture.Pixels) -> [[Int16]] {
            (0 ..< picture.height).map { y in
                stride(from: 0, to: picture.width, by: 4).map { Int16(picture.data[(y * picture.width + $0) * 4]) }
            }
        }
        let scale = CGFloat(rest.height) / height
        let resting = rows(rest)
        // One line is looked for in the other pictures: the line both texts
        // share, above the newest of the longer one.
        let row = upwards ? 19 : 2
        let band = Int(CGFloat(row) * scale) ..< Int(CGFloat(row + 15) * scale)
        let way = upwards ? -1 : 1
        return pictures.map { picture in
            let frame = rows(picture)
            let misfits = (0 ... Int((upwards ? 17 : 30) * scale)).map {
                misfit(frame, resting, band, shift: way * $0)
            }
            let best = misfits.indices.min { misfits[$0] < misfits[$1] } ?? 0
            return Int((CGFloat(best) / scale).rounded())
        }
    }

    private static func misfit(_ frame: [[Int16]], _ rest: [[Int16]], _ band: Range<Int>, shift: Int) -> Double {
        var sum = 0.0
        for y in band where y + shift >= 0 && y + shift < frame.count {
            sum += Double(zip(frame[y + shift], rest[y]).reduce(0) { $0 + Int(abs($1.0 - $1.1)) })
        }
        return sum / Double(max(1, band.count))
    }
}

/// Pictures of a window taken on a thread of its own, while the main thread
/// does whatever it does.
private final class Camera: @unchecked Sendable {
    private let window: CGWindowID
    private let size: CGSize
    private let lock = NSLock()
    private var pictures: [WindowCapture.Pixels] = []
    private var running = true
    private let finished = DispatchSemaphore(value: 0)

    init(window: CGWindowID, size: CGSize) {
        self.window = window
        self.size = size
    }

    func start() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                // Thirty a second are enough to see the slide and its order.
                Thread.sleep(forTimeInterval: 1.0 / 30)
                if let picture = WindowCapture.picture(
                    of: window, crop: CGRect(origin: .zero, size: size), windowSize: size
                ) {
                    lock.withLock { pictures.append(picture) }
                }
            }
            finished.signal()
        }
    }

    func stop() -> [WindowCapture.Pixels] {
        lock.withLock { running = false }
        finished.wait()
        return lock.withLock { pictures }
    }
}

/// The live text as the card drew it before it was drawn by the line.
private struct OneBlock: View {
    let text: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                Text(text)
                    .font(HUDTheme.liveFont)
                    .lineSpacing(HUDTheme.liveLineSpacing)
                    .hudInk(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, HUDTheme.padding)
                    .padding(.bottom, HUDTheme.liveBottomPadding)
                    .id("bottom")
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.bottom)
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }
}

/// A repeatable stream of random numbers.
private struct Seeded: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &+ 0x9E37_79B9_7F4A_7C15
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
