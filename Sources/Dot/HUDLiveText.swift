import AppKit
import CoreText
import DotCore
import QuartzCore
import SwiftUI

/// The live text broken into lines that keep their words.
///
/// Once a line is followed by another, the words on it stay on it: new text is
/// compared with the old word by word, and each line goes on holding its own.
/// A line that no longer fits the width is broken again, and every line after
/// it with it. The last line is open and takes words until they overflow it.
///
/// Only the lines that can be on screen are measured, so words added to a long
/// text cost what they cost in a short one. A line out of sight may therefore
/// hold words that no longer fit it until it comes back into sight.
struct LiveTextLines {
    /// How many lines at the end of the text are measured: the two on screen
    /// and the one above them.
    static let onScreen = 3

    let font: NSFont
    let width: CGFloat
    private(set) var text = ""
    /// How many UTF-16 units the last update handed to the typesetter.
    private(set) var measuredLength = 0
    /// The UTF-16 offset at which each line starts.
    private var starts: [Int] = []
    private var units: [UInt16] = []
    private var readsRightToLeft = false
    /// Whether the text holds Japanese kana. A lone line of it must be told,
    /// or its punctuation is set wider than in the text as a whole.
    private(set) var holdsKana = false

    init(font: NSFont, width: CGFloat) {
        self.font = font
        self.width = width
    }

    var count: Int { starts.count }

    /// The words of one line, without the space that ends it.
    ///
    /// A line that would read in the other direction on its own, such as one
    /// that begins with a Hebrew word in an English sentence, is marked with the
    /// direction of the whole text.
    subscript(line: Int) -> String {
        let end = line + 1 < starts.count ? starts[line + 1] : units.count
        let words = String(decoding: units[starts[line] ..< trimmed(starts[line], end)], as: UTF16.self)
        guard let own = Self.direction(of: words), own != readsRightToLeft else { return words }
        return (readsRightToLeft ? "\u{200F}" : "\u{200E}") + words
    }

    mutating func update(_ newText: String) {
        guard newText != text else { return }
        let new = Array(newText.utf16)
        starts = Self.kept(starts, from: units, to: new)
        units = new
        text = newText
        readsRightToLeft = Self.direction(of: newText) ?? false
        holdsKana = new.contains { 0x3041 ... 0x30FF ~= $0 }
        measuredLength = 0
        guard !new.isEmpty else { return }

        // The last line is open. The finished lines above it that can be seen
        // are kept while their words still fit.
        var line = max(0, starts.count - Self.onScreen)
        while line < starts.count - 1, fits(line) {
            line += 1
        }
        breakAgain(from: line)
    }

    // MARK: Keeping the words on their lines

    /// Where the lines of `old` start in `new`: each at the word it started
    /// with, or at the word that took that word's place.
    private static func kept(_ starts: [Int], from old: [UInt16], to new: [UInt16]) -> [Int] {
        guard !new.isEmpty else { return [] }
        guard !starts.isEmpty else { return [0] }
        let shorter = min(old.count, new.count)
        var prefix = 0
        while prefix < shorter, old[prefix] == new[prefix] {
            prefix += 1
        }
        if prefix == old.count { return starts }
        var suffix = 0
        while suffix < shorter - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            suffix += 1
        }

        // The stretch that changed, widened to whole words.
        let shift = new.count - old.count
        var from = max(0, prefix - 1)
        while from > 0, !isWordStart(old, from) {
            from -= 1
        }
        var to = old.count - suffix
        while to < old.count, !(isWordStart(old, to) && isWordStart(new, to + shift)) {
            to += 1
        }
        let before = words(old, from ..< to)
        let after = words(new, from ..< to + shift)
        let places = places(of: before, in: after)

        var kept = [0]
        var word = 0
        // The first line starts at the start whatever is put in front of it.
        for start in starts.dropFirst() {
            var place = start
            if start >= to {
                place = start + shift
            } else if start > from {
                while word + 1 < before.count, before[word + 1].start <= start {
                    word += 1
                }
                let taken = places[word]
                if taken < after.count {
                    // A line that starts inside a word, as in a long address,
                    // starts inside the new word too, between two characters.
                    var inside = start - before[word].start
                    // Behind the change, it moves by what the word gained or
                    // lost, so that it keeps the letters it started with.
                    let same = zip(before[word].units, after[taken].units).prefix { $0 == $1 }.count
                    let gained = after[taken].units.count - before[word].units.count
                    if inside > 0, inside > same || (inside == same && gained > 0) {
                        inside = max(same, inside + gained)
                    }
                    inside = min(inside, max(0, after[taken].units.count - 1))
                    if inside > 0 {
                        inside = (String(decoding: after[taken].units, as: UTF16.self) as NSString)
                            .rangeOfComposedCharacterSequence(at: inside).location
                    }
                    place = after[taken].start + inside
                } else {
                    place = to + shift
                }
            }
            while place < new.count, isSpace(new[place]) {
                place += 1
            }
            if place < new.count, place > kept[kept.count - 1] {
                kept.append(place)
            }
        }
        return kept
    }

    /// For every word of `before`, the word of `after` that stands for it: the
    /// same word where it is still there, otherwise the one that replaced it.
    private static func places(of before: [Word], in after: [Word]) -> [Int] {
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in after.map(\.units).difference(from: before.map(\.units)) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        var places = [Int](repeating: after.count, count: before.count)
        var old = 0
        var new = 0
        while old < before.count {
            if !removed.contains(old), !inserted.contains(new) {
                places[old] = new
                old += 1
                new += 1
                continue
            }
            let oldFirst = old
            let newFirst = new
            while removed.contains(old) { old += 1 }
            while inserted.contains(new) { new += 1 }
            for index in oldFirst ..< old {
                places[index] = newFirst + min(index - oldFirst, max(0, new - newFirst - 1))
            }
        }
        return places
    }

    private struct Word {
        let start: Int
        /// The word without the space after it.
        let units: [UInt16]
    }

    private static func words(_ units: [UInt16], _ range: Range<Int>) -> [Word] {
        var words: [Word] = []
        var start = range.lowerBound
        while start < range.upperBound {
            var end = start + 1
            while end < range.upperBound, !isWordStart(units, end) {
                end += 1
            }
            var last = end
            while last > start, isSpace(units[last - 1]) {
                last -= 1
            }
            words.append(Word(start: start, units: Array(units[start ..< last])))
            start = end
        }
        return words
    }

    /// Whether a word begins at `index`: after a space, or on either side of a
    /// character of a script that is written without spaces.
    private static func isWordStart(_ units: [UInt16], _ index: Int) -> Bool {
        guard index > 0, index < units.count else { return true }
        if isSpace(units[index]) { return false }
        return isSpace(units[index - 1]) || isWrittenWithoutSpaces(units[index])
            || isWrittenWithoutSpaces(units[index - 1])
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x0A || unit == 0x09 || unit == 0x0D || unit == 0x3000
    }

    /// Ideographs, kana and their punctuation.
    private static func isWrittenWithoutSpaces(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x3000: false
        case 0x2E80 ... 0x9FFF, 0xF900 ... 0xFAFF, 0xFF00 ... 0xFF60: true
        default: false
        }
    }

    /// Whether the first letter is read from the right, or `nil` without one.
    private static func direction(of text: String) -> Bool? {
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0590 ... 0x08FF, 0xFB1D ... 0xFDFF, 0xFE70 ... 0xFEFF, 0x10800 ... 0x10FFF, 0x1E800 ... 0x1EFFF:
                return true
            default:
                return false
            }
        }
        return nil
    }

    // MARK: Measuring

    private func trimmed(_ start: Int, _ end: Int) -> Int {
        var end = end
        while end > start, Self.isSpace(units[end - 1]) {
            end -= 1
        }
        return end
    }

    private mutating func typesetter(_ range: Range<Int>) -> CTTypesetter {
        measuredLength += range.count
        return CTTypesetterCreateWithAttributedString(NSAttributedString(
            string: String(decoding: units[range], as: UTF16.self), attributes: [.font: font]
        ))
    }

    private mutating func fits(_ line: Int) -> Bool {
        let range = starts[line] ..< trimmed(starts[line], starts[line + 1])
        guard !range.isEmpty else { return true }
        return CTTypesetterSuggestLineBreak(typesetter(range), 0, Double(width)) >= range.count
    }

    /// Breaks the text from the start of `line` to its end, a line at a time.
    private mutating func breakAgain(from line: Int) {
        let first = starts[line]
        starts.removeSubrange((line + 1)...)
        let setter = typesetter(first ..< units.count)
        var offset = 0
        while true {
            offset += max(1, CTTypesetterSuggestLineBreak(setter, offset, Double(width)))
            var next = first + offset
            while next < units.count, Self.isSpace(units[next]) {
                next += 1
            }
            guard next < units.count else { return }
            offset = next - first
            starts.append(next)
        }
    }
}

/// The live text under the recording card's header: the two newest lines, and
/// the one above them for as long as it takes to move out of sight.
///
/// Each line is a text of its own, placed by its number in the take, so a line
/// that is on screen is never laid out again. A new line stands in its place at
/// once, and the layer of the three lines slides there from one line below. The
/// render server plays that slide, so it costs the main thread nothing and runs
/// on while it is busy. With reduced motion, and for any other change in the
/// number of lines, such as the take being cleared, nothing slides. The words
/// themselves appear as they arrive.
struct HUDLiveTextView: NSViewRepresentable {
    let text: String
    var cardWidth: CGFloat = HUDState.liveWidth
    /// Whether a new line moves in.
    let moves: Bool

    func makeNSView(context _: Context) -> HUDLiveTextNSView {
        HUDLiveTextNSView()
    }

    func updateNSView(_ view: HUDLiveTextNSView, context: Context) {
        view.show(text, cardWidth: cardWidth, moves: moves, in: context.environment)
    }

    func sizeThatFits(_: ProposedViewSize, nsView _: HUDLiveTextNSView, context _: Context) -> CGSize? {
        CGSize(width: cardWidth, height: HUDLiveTextNSView.areaHeight)
    }
}

/// The clip of the live text, around the hosting view whose layer slides.
final class HUDLiveTextNSView: NSView {
    /// How long a new line takes to move into place.
    static let moveDuration: CFTimeInterval = 0.18
    static let areaHeight = HUDState.liveHeight - HUDState.headerHeight

    private let block = NSHostingView(rootView: AnyView(EmptyView()))
    private var lines: LiveTextLines?
    /// Numbers the slides, so that each has a key of its own: the layer does
    /// not list an animation added without one.
    private var slides = 0

    override var isFlipped: Bool { true }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
        block.wantsLayer = true
        block.sizingOptions = []
        addSubview(block)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("HUDLiveTextNSView is built in code")
    }

    /// The lines are read as the one text they are.
    override func accessibilityChildren() -> [Any]? { [] }

    func show(_ text: String, cardWidth: CGFloat, moves: Bool, in environment: EnvironmentValues) {
        let width = max(0, cardWidth - HUDTheme.padding * 2)
        if lines?.width != width {
            lines = LiveTextLines(font: HUDTheme.liveNSFont, width: width)
        }
        let before = lines!.count
        let changed = text != lines!.text
        lines!.update(text)
        let now = lines!
        setAccessibilityValue(text)

        // The height SwiftUI gives one line of this face.
        let lineHeight = (now.font.ascender - now.font.descender).rounded()
        let step = lineHeight + HUDTheme.liveLineSpacing
        // The block reaches two lines above the clip, so that the line leaving
        // it and the one above that are drawn while they slide.
        let above = step * CGFloat(LiveTextLines.onScreen - 1)
        let height = Self.areaHeight + above
        // The newest line rests on the card's padding.
        let newest = above + Self.areaHeight - HUDTheme.liveBottomPadding - lineHeight
        block.frame = CGRect(x: 0, y: -above, width: cardWidth, height: height)
        block.rootView = AnyView(
            ZStack(alignment: .topLeading) {
                ForEach(max(0, now.count - LiveTextLines.onScreen) ..< now.count, id: \.self) { number in
                    Text(verbatim: now[number])
                        .font(HUDTheme.liveFont)
                        .lineLimit(1)
                        .fixedSize()
                        .offset(y: newest - CGFloat(now.count - 1 - number) * step)
                        .transition(.identity)
                }
            }
            .typesettingLanguage(Locale.Language(identifier: "ja"), isEnabled: now.holdsKana)
            .hudInk(.secondary)
            .frame(width: width, height: height, alignment: .topLeading)
            .padding(.horizontal, HUDTheme.padding)
            .accessibilityHidden(true)
            .environment(\.self, environment)
            .transaction { $0.animation = nil }
        )
        guard changed else { return }
        // The new lines are drawn now, so that they reach the screen in the
        // same transaction as the slide that starts below their place.
        block.layoutSubtreeIfNeeded()
        if moves, before > 0, now.count == before + 1 {
            slide(by: step)
        } else if now.count != before {
            block.layer?.removeAllAnimations()
        }
    }

    /// Slides the block to where it now stands from `distance` below. Added to
    /// whatever is still moving, so a second line makes nothing jump.
    private func slide(by distance: CGFloat) {
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.isAdditive = true
        slide.fromValue = distance
        slide.toValue = 0
        slide.duration = Self.moveDuration
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        slides += 1
        block.layer?.add(slide, forKey: "slide \(slides)")
    }
}

extension EnvironmentValues {
    /// Whether the card's live text moves when a new line begins.
    @Entry var liveTextMoves = true
}
