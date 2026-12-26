import AppKit
import CryptoKit
import DotCore
@testable import Dot
import SwiftUI
import XCTest

/// The lattice the drawing owns; see ``HUDWaveform/MatrixLattice``.
private typealias MatrixLattice = HUDWaveform.MatrixLattice

/// The grid stands still and the voice runs through it: every dot keeps its
/// place, and on every tick it takes the sample two ticks further back for each
/// column it stands from the right.
///
/// A grid that slid by part of its own spacing on each frame was read as a
/// flicker, and a late frame showed as a flash, so nothing on it moves now. The
/// measurements are of the view's own list of dots and of the picture, so what
/// is described is what the card drew.
///
/// No window is ever put on a display: a render is hosted off screen and captured
/// with `cacheDisplay`, exactly as ``VisualizerLiftTests`` and
/// ``VisualizerRedesignTests`` do.
@MainActor
final class MatrixGridTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    /// The pixels per point of every render.
    static let scale = 2
    /// The recording card's waveform canvas, in points.
    static var canvas: CGSize { MatrixRenderTests.cardWaveformSize() }
    /// The pitch of the card's lattice, in points.
    static var pitch: CGFloat { MatrixLattice.pitch(forHeight: canvas.height) }

    // MARK: - Nothing moves

    /// Over three seconds of a voice every frame puts its dots on the same
    /// places: whole columns of five, flush with the edges.
    func testNoDotEverMoves() throws {
        let frames = Self.meteredFrames(seconds: 3)
        XCTAssertGreaterThan(frames.count, 150, "the run is too short to measure")
        let size = Self.canvas
        let places = Self.places(in: size)
        for (index, frame) in frames.enumerated() {
            let drawn = frame.dots(in: size).map { Place($0) }
            XCTAssertEqual(Set(drawn), places, "frame \(index)")
            XCTAssertEqual(drawn.count, places.count, "frame \(index)")
        }
    }

    /// A frame that comes late, by one tick or by many, finds every dot where
    /// the frame before it left it.
    func testALateFrameMovesNoDot() {
        let frames = Self.meteredFrames(seconds: 3)
        let size = Self.canvas
        var index = 60
        var previous = Set(frames[index].dots(in: size).map { Place($0) })
        for gap in [1, 2, 3, 6, 12, 30] {
            index += gap
            var late = frames[index]
            late.phase = 0.9
            late.time += 0.4
            let drawn = Set(late.dots(in: size).map { Place($0) })
            XCTAssertEqual(drawn, previous, "after a gap of \(gap) frames")
            previous = drawn
        }
    }

    /// On every tick, the dot `column` places from the right holds the sample
    /// measured two ticks per column ago.
    func testEveryDotFollowsTheSampleTwoTicksPerColumnBackOnEveryTick() {
        let size = Self.canvas
        // Each sample carries its own number, rising, so a dot names the sample
        // it holds.
        func value(_ tick: Int) -> Double { 0.001 * Double(tick) }
        var seen = 0
        for newest in 400 ..< 412 {
            let ring = (newest - VoiceMeter.historyLength + 1 ... newest).map { tick in
                let band = value(tick)
                return AudioSpectrumFrame(bands: (band, band, band, band, band), sample: tick)
            }
            let view = HUDWaveform(
                visualizer: .matrix,
                halfHeights: [],
                history: [Double](repeating: 0, count: VoiceMeter.historyLength),
                spectrumHistory: ring,
                phase: 0.5,
                ceiling: 1
            )
            for dot in view.matrixDots(in: size) {
                XCTAssertEqual(dot.energy, value(newest - 2 * dot.column), accuracy: 1e-12,
                               "tick \(newest) column \(dot.column) row \(dot.row)")
                seen += 1
            }
        }
        XCTAssertEqual(seen, 12 * Self.places(in: size).count)
    }

    // MARK: - MS3 No blob

    /// Two dots never join, at the loudest level the grid can draw.
    ///
    /// Every band at one is every dot at its widest and brightest: the darkest
    /// point between two neighbouring dots has to stay under a third of the light
    /// at a dot's centre, along a row and along a column. The haloes are added to
    /// the card with `plusLighter` and stop at half a pitch, so they meet only at
    /// the empty midpoint between two dots, where their falloff has reached zero.
    func testMS3NoTwoDotsAreJoinedAtFullLevel() throws {
        let size = Self.canvas
        let ring = [AudioSpectrumFrame](
            repeating: AudioSpectrumFrame(bands: (1, 1, 1, 1, 1)),
            count: VoiceMeter.historyLength
        )
        let view = HUDWaveform(
            visualizer: .matrix,
            halfHeights: [],
            history: [1],
            spectrumHistory: ring,
            ceiling: 1
        )
        let bitmap = try rasterise(Self.pane(view), size: size)
        let dots = view.matrixDots(in: size)
        let columns = MatrixLattice.columnCount(for: size)
        XCTAssertEqual(dots.count, columns * MatrixLattice.rows, "the grid is not whole")

        func luminance(_ point: CGPoint) -> Double {
            Self.luminance(bitmap, at: (Double(point.x), Double(point.y)), scale: Self.scale)
        }
        var worstHorizontal = 0.0
        var worstVertical = 0.0
        var pairs = 0
        for dot in dots where dot.reveal == 1 {
            for neighbour in dots where neighbour.row == dot.row
                && neighbour.column == dot.column + 1
            {
                pairs += 1
                let midpoint = CGPoint(
                    x: (dot.centre.x + neighbour.centre.x) / 2,
                    y: dot.centre.y
                )
                let ratio = luminance(midpoint) / max(min(luminance(dot.centre), luminance(neighbour.centre)), 1e-9)
                worstHorizontal = max(worstHorizontal, ratio)
            }
            for neighbour in dots where neighbour.column == dot.column
                && neighbour.row == dot.row + 1
            {
                pairs += 1
                let midpoint = CGPoint(
                    x: dot.centre.x,
                    y: (dot.centre.y + neighbour.centre.y) / 2
                )
                let ratio = luminance(midpoint) / max(min(luminance(dot.centre), luminance(neighbour.centre)), 1e-9)
                worstVertical = max(worstVertical, ratio)
            }
        }
        let brightest = dots.map { luminance($0.centre) }.max() ?? 0
        print(String(
            format: "MS3 %d pairs over %d dots at full level: worst midpoint/dot along a row %.4f, along a column %.4f, brightest centre %.4f, surface %.4f",
            pairs,
            dots.count,
            worstHorizontal,
            worstVertical,
            brightest,
            luminance(CGPoint(x: size.width - 1, y: size.height - 1))
        ))
        XCTAssertGreaterThan(pairs, 50, "too few interior pairs were measured")
        XCTAssertLessThanOrEqual(worstHorizontal, 0.35, "two dots in a row are joined by their light")
        XCTAssertLessThanOrEqual(worstVertical, 0.35, "two dots in a column are joined by their light")

        // The picture the measurement is read on.
        if let directory = Self.evidence {
            try write(Self.pane(view), size: size, named: "matrix-allmax.png", to: directory)
        }
    }

    // MARK: - MS4 Glow bound

    /// A lit dot's light ends at half a pitch from its centre.
    ///
    /// One pair of samples is lit on an otherwise silent grid, and the render is
    /// compared with the same grid with every band at zero: outside half a pitch
    /// plus half a point of the lit dot's centre no pixel may differ.
    func testMS4TheGlowIsContainedInHalfAPitch() throws {
        let size = Self.canvas
        let pitch = Double(Self.pitch)
        var ring = [AudioSpectrumFrame](repeating: .zero, count: VoiceMeter.historyLength)
        // The samples four and five ticks back are the lit ones, so the lit
        // dots are the third column from the right.
        let lit = pow(1.0, 1.0 / 1.6)
        ring[VoiceMeter.historyLength - 5] = AudioSpectrumFrame(bands: (lit, lit, lit, lit, lit))
        ring[VoiceMeter.historyLength - 6] = AudioSpectrumFrame(bands: (lit, lit, lit, lit, lit))
        let view = HUDWaveform(
            visualizer: .matrix,
            halfHeights: [],
            history: [0],
            spectrumHistory: ring,
            ceiling: 1
        )
        let dark = HUDWaveform(
            visualizer: .matrix,
            halfHeights: [],
            history: [0],
            spectrumHistory: [AudioSpectrumFrame](repeating: .zero, count: VoiceMeter.historyLength),
            ceiling: 1
        )
        let dots = view.matrixDots(in: size)
        let litDots = dots.filter { $0.reveal == 1 }
        XCTAssertEqual(litDots.count, MatrixLattice.rows, "the lit pair did not draw one dot per band")
        let bitmap = try rasterise(Self.pane(view), size: size)
        let empty = try rasterise(Self.pane(dark), size: size)
        let reach = pitch / 2 + 0.5

        var worst = 0.0
        var worstAt = (x: 0, y: 0)
        var checked = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let px = Double(x) / Double(Self.scale)
                let py = Double(y) / Double(Self.scale)
                let outside = litDots.allSatisfy { dot in
                    let dx = px - Double(dot.centre.x)
                    let dy = py - Double(dot.centre.y)
                    return (dx * dx + dy * dy).squareRoot() > reach
                }
                guard outside else { continue }
                checked += 1
                let difference = abs(
                    Self.luminance(bitmap, at: (px, py), scale: Self.scale)
                        - Self.luminance(empty, at: (px, py), scale: Self.scale)
                )
                if difference > worst {
                    worst = difference
                    worstAt = (x, y)
                }
            }
        }
        print(String(
            format: "MS4 %d pixels beyond %.2f pt of the %d lit dots, worst difference %.6f at (%d, %d)",
            checked,
            reach,
            litDots.count,
            worst,
            worstAt.x,
            worstAt.y
        ))
        XCTAssertGreaterThan(checked, 1000, "nothing was measured outside the glow")
        XCTAssertEqual(worst, 0, accuracy: 1e-9, "a lit dot's light reaches past half a pitch")
    }

    // MARK: - Edges

    /// The outermost columns stand half a spacing from the edges and every dot
    /// is drawn whole at full ink, the newest as much as any other.
    func testEveryColumnIsWholeAndFlushWithTheEdges() throws {
        let size = Self.canvas
        let ring = [AudioSpectrumFrame](
            repeating: AudioSpectrumFrame(bands: (0.9, 0.8, 0.7, 0.6, 0.5)),
            count: VoiceMeter.historyLength
        )
        let view = HUDWaveform(
            visualizer: .matrix,
            halfHeights: [],
            history: [0.9],
            spectrumHistory: ring,
            ceiling: 1
        )
        let dots = view.matrixDots(in: size)
        let newest = try XCTUnwrap(dots.map { Double($0.centre.x) }.max())
        let oldest = try XCTUnwrap(dots.map { Double($0.centre.x) }.min())
        XCTAssertEqual(Double(size.width) - newest, Double(Self.pitch) / 2, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(oldest, Double(Self.pitch * MatrixLattice.maximumRadiusShare))
        XCTAssertLessThan(oldest, Double(Self.pitch) * 1.5, "a column is missing at the left")
        for dot in dots {
            XCTAssertLessThanOrEqual(dot.centre.x + dot.radius, size.width)
            XCTAssertGreaterThanOrEqual(dot.centre.x - dot.radius, 0)
        }
        let bitmap = try rasterise(Self.pane(view), size: size)
        let right = dots.filter { $0.column == 0 }.map {
            Self.luminance(bitmap, at: (Double($0.centre.x), Double($0.centre.y)), scale: Self.scale)
        }
        let next = dots.filter { $0.column == 1 }.map {
            Self.luminance(bitmap, at: (Double($0.centre.x), Double($0.centre.y)), scale: Self.scale)
        }
        for (first, second) in zip(right, next) {
            XCTAssertEqual(first, second, accuracy: 2.0 / 255, "the newest column is faded")
        }
    }

    // MARK: - Samples alone

    /// The picture is a picture of the samples: the clock, the phase between two
    /// ticks and a request for reduced motion do not change a pixel.
    func testThePictureDependsOnTheSamplesAlone() throws {
        let size = Self.canvas
        let ring = Self.scriptedRing(at: 2.4)
        let history = VisualizerTile.history(at: VisualizerTile.stillTime)
        func frame(time: Double, phase: Double, reduced: Bool) -> HUDWaveform {
            HUDWaveform(
                visualizer: .matrix,
                halfHeights: [],
                history: history,
                spectrumHistory: ring,
                phase: phase,
                time: time,
                ceiling: 1,
                reduceMotionOverride: reduced
            )
        }
        let first = try PNG(rasterise(Self.pane(frame(time: 1.0, phase: 0.25, reduced: false)), size: size))
        for other in [
            frame(time: 5.0 + 1.0 / 60, phase: 0.80, reduced: false),
            frame(time: 1.0, phase: 0.25, reduced: true),
        ] {
            XCTAssertEqual(try PNG(rasterise(Self.pane(other), size: size)), first)
        }
        XCTAssertTrue(frame(time: 1, phase: 0, reduced: false).matrixDots(in: size).contains { $0.reveal > 0 })
    }

    /// The Settings tile draws this view on the script's clock: its dots stay
    /// put while the samples it is given move on.
    func testTheSettingsTileKeepsItsDotsStill() {
        let size = CGSize(width: 200, height: 22)
        func tile(_ time: Double) -> [MatrixLattice.Dot] {
            HUDWaveform(
                visualizer: .matrix,
                halfHeights: [],
                history: VisualizerTile.history(at: time),
                spectrumHistory: VisualizerTile.spectrum(at: time),
                phase: DictationScript.phase(at: time),
                time: time,
                level: 0.68,
                pulse: 0.25
            ).matrixDots(in: size)
        }
        let first = tile(VisualizerTile.stillTime)
        let later = tile(VisualizerTile.stillTime + 1 / VoiceMeter.sampleRate)
        XCTAssertEqual(first.map(\.centre), later.map(\.centre))
        XCTAssertNotEqual(first.map(\.energy), later.map(\.energy), "the tile's voice did not move on")
    }

    // MARK: - MS8 The other styles

    /// The other four styles draw the same bytes as the tree before the change.
    ///
    /// The frames are the ones ``VisualizerLiftTests/testBlackCardFrames`` writes,
    /// drawn through the real recording card on the black material at twice the
    /// points. The base tree's frames are written by the harness in
    /// `/tmp/dot-matrix-base`, so the comparison is two trees rather than one.
    /// They are a record of one tree rather than a fixture of this one: a later
    /// change to another style repaints its frames on purpose. The comparison
    /// therefore runs only when `DOT_MATRIX_BASE_FRAMES` names that directory.
    func testMS8TheOtherStylesAreUnchanged() throws {
        guard let path = DotMigration.environment("MATRIX_BASE_FRAMES") else {
            throw XCTSkip("DOT_MATRIX_BASE_FRAMES is not set, so nothing was compared")
        }
        let base = URL(fileURLWithPath: path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: base.path) else {
            throw XCTSkip("the base tree's frames are not at \(base.path)")
        }
        let size = Self.cardSize
        var compared = 0
        for visualizer in [HUDVisualizer.stretch, .filament, .silk, .haloEdge] {
            for moment in Self.moments {
                let name = String(format: "base-black-%@-t%.2f.png", Self.slug(visualizer), moment)
                let url = base.appendingPathComponent(name)
                guard let baseData = try? Data(contentsOf: url) else {
                    return XCTFail("the base tree's \(name) is missing")
                }
                let snapshot = VisualizerRedesignTests.previewSnapshot(at: moment)
                let data = try PNG(rasterise(Self.card(snapshot, visualizer, time: moment), size: size))
                let work = Self.hash(data)
                let before = Self.hash(baseData)
                compared += 1
                print("MS8 \(name) base \(before) work \(work) \(work == before ? "identical" : "DIFFERENT")")
                XCTAssertEqual(work, before, "\(visualizer) at t\(moment) is a different picture")
            }
        }
        XCTAssertEqual(compared, 8, "a style or a moment was not compared")
    }

    // MARK: - MS9 Glass

    /// The grid reads over the card's glass, on both backdrops.
    ///
    /// The material is composited by the window server, so the only picture of it
    /// is a capture of the window, at the two backdrops the material is measured
    /// on: a white page at 0.92 and a dark one at 0.12. The brightest dot is
    /// measured against the material behind it, in WCAG contrast.
    func testMS9TheGridReadsOverTheGlass() throws {
        let room = CGSize(width: 400, height: 160)
        let cardSize = Self.cardSize
        let cardRect = CGRect(
            x: (room.width - cardSize.width) / 2,
            y: (room.height - cardSize.height) / 2,
            width: cardSize.width,
            height: cardSize.height
        )
        let loud = VisualizerRedesignTests.previewSnapshot(at: Self.moments[1])
        let fullest = VisualizerRedesignTests.Snapshot(
            history: [Double](repeating: 1, count: Waveform.historyLength),
            spectrum: [AudioSpectrumFrame](
                repeating: AudioSpectrumFrame(bands: (1, 1, 1, 1, 1)),
                count: Waveform.historyLength
            ),
            ceiling: 1,
            level: 1,
            phase: loud.phase
        )
        let silence = VisualizerRedesignTests.Snapshot(
            history: [Double](repeating: 0, count: Waveform.historyLength),
            spectrum: [AudioSpectrumFrame](repeating: .zero, count: Waveform.historyLength),
            ceiling: 1,
            level: 0,
            phase: 0.4
        )
        var measured: [String: Double] = [:]
        for backdrop in [
            (name: "bright", colour: Color(red: 0.92, green: 0.92, blue: 0.92)),
            (name: "dark", colour: Color(red: 0.12, green: 0.12, blue: 0.12)),
        ] {
            let quiet = try capture(backdrop.colour, of: Self.glassCard(silence, time: Self.moments[1]), size: room)
            let picture = try capture(backdrop.colour, of: Self.glassCard(fullest, time: Self.moments[1]), size: room)
            let box = WindowCapture.Rect.points(
                cardRect,
                scaleX: CGFloat(picture.width) / room.width,
                scaleY: CGFloat(picture.height) / room.height
            )
            if picture.width != quiet.width || picture.height != quiet.height {
                return XCTFail(
                    "the window server returned the two captures at different sizes "
                        + "(\(quiet.width)x\(quiet.height) and \(picture.width)x\(picture.height))"
                )
            }
            guard let changed = WindowCapture.changedBounds(picture, quiet, threshold: 6) else {
                return XCTFail("the grid drew nothing on the \(backdrop.name) backdrop")
            }
            let region = WindowCapture.Rect(
                x: max(box.x, changed.x),
                y: max(box.y, changed.y),
                width: min(box.x + box.width, changed.x + changed.width) - max(box.x, changed.x),
                height: min(box.y + box.height, changed.y + changed.height) - max(box.y, changed.y)
            )
            var ink: [(luminance: Double, colour: (Double, Double, Double))] = []
            var materialPixels: [(luminance: Double, colour: (Double, Double, Double))] = []
            for y in region.y..<(region.y + region.height) {
                for x in region.x..<(region.x + region.width) {
                    let colour = picture.pixel(x, y)
                    let quietColour = quiet.pixel(x, y)
                    let change = abs(colour.0 - quietColour.0)
                        + abs(colour.1 - quietColour.1)
                        + abs(colour.2 - quietColour.2)
                    let entry = (WindowCapture.luminance(colour), colour)
                    if change > 6 {
                        ink.append(entry)
                    } else {
                        materialPixels.append(entry)
                    }
                }
            }
            ink.sort { $0.luminance < $1.luminance }
            materialPixels.sort { $0.luminance < $1.luminance }
            let material = materialPixels[materialPixels.count / 2]
            let brightest = ink[ink.count - 1]
            let ratio = WindowCapture.contrast(brightest.colour, material.colour)
            measured[backdrop.name] = ratio
            print(String(
                format: "MS9 glass %@: region (%d, %d, %d, %d), material %.4f, brightest %.4f, contrast %.3f:1",
                backdrop.name,
                region.x,
                region.y,
                region.width,
                region.height,
                material.luminance,
                brightest.luminance,
                ratio
            ))
            if let directory = Self.evidence {
                try write(picture, named: "matrix-glass-\(backdrop.name)-t6.96.png", to: directory)
            }
        }
        let bright = try XCTUnwrap(measured["bright"], "the bright backdrop was not measured")
        let dark = try XCTUnwrap(measured["dark"], "the dark backdrop was not measured")
        print(String(format: "MS9 the brightest dot reads %.3f:1 on the bright glass and %.3f:1 on the dark", bright, dark))
        // Offscreen windows have no display, so live light/dark Glass adaptation cannot be shown here.
        XCTAssertGreaterThan(bright, 1.4, "the brightest dot draws no visible ink against the bright glass: \(bright):1")
    }

    // MARK: - Places

    private struct Place: Hashable {
        let column: Int
        let row: Int
        let x: CGFloat
        let y: CGFloat

        init(_ dot: MatrixLattice.Dot) {
            column = dot.column
            row = dot.row
            x = dot.centre.x
            y = dot.centre.y
        }

        init(column: Int, row: Int, centre: CGPoint) {
            self.column = column
            self.row = row
            x = centre.x
            y = centre.y
        }
    }

    private static func places(in size: CGSize) -> Set<Place> {
        Set((0 ..< MatrixLattice.columnCount(for: size)).flatMap { column in
            (0 ..< MatrixLattice.rows).map { row in
                Place(column: column, row: row, centre: MatrixLattice.centre(
                    column: column, row: row, forHeight: size.height, width: size.width
                ))
            }
        })
    }

    // MARK: - The metered frames

    /// One frame of the card: what the meter held, on the meter's clock.
    private struct Frame {
        var time: Double
        var phase: Double
        var history: [Double]
        var spectrum: [AudioSpectrumFrame]
        /// How many samples the meter had written.
        var written: Int

        /// The dots this frame draws on a canvas, by the view's own rules.
        @MainActor
        func dots(in size: CGSize) -> [MatrixLattice.Dot] {
            HUDWaveform(
                visualizer: .matrix,
                halfHeights: [],
                history: history,
                spectrumHistory: spectrum,
                writtenSamples: written,
                phase: phase,
                time: time,
                ceiling: 1
            ).matrixDots(in: size)
        }
    }

    /// Three seconds of a voice, pushed at 240 Hz and read every fourth push.
    ///
    /// The meter is the app's own, fed the demonstration's decibels, and the
    /// spectrum is the card's path: the per-voice window, the attack and release
    /// smoothing, and the 60 Hz ring. The ring gains a sample on the tick the
    /// meter closes rather than on an accumulator of its own, so its newest slot
    /// is the tick the view reads: the grid's contract is that a sample keeps its
    /// slot while the ring advances past it, and a second clock that drifted from
    /// the meter's by a fraction of a sample would break it.
    ///
    /// - Parameter seconds: how long the run lasts.
    /// - Returns: the frames the card would draw, sixty a second.
    private static func meteredFrames(seconds: Double) -> [Frame] {
        let meter = VoiceMeter()
        meter.setCalibration(nil)
        var scale = SpectrumScale()
        var smoothed = AudioSpectrumFrame.zero
        var ring = [AudioSpectrumFrame](repeating: .zero, count: VoiceMeter.historyLength)
        var appended = -1
        var frames: [Frame] = []
        let rate = 240.0
        for step in 0...Int(seconds * rate) {
            let now = Double(step) / rate
            meter.push(decibels: -58 + DictationScript.level(at: now) * 50, now: now)
            let dt = 1 / rate
            let scaled = scale.normalise(DictationScript.bands(at: now), dt: dt)
            smoothed = MatrixRenderTests.smooth(smoothed, towards: scaled, dt: dt)
            let tick = HUDWaveform.Stretch.newestSample(at: now, phase: meter.phase)
            while appended < tick {
                ring.removeFirst()
                ring.append(smoothed)
                appended += 1
            }
            guard step % 4 == 0 else { continue }
            frames.append(Frame(
                time: now, phase: meter.phase, history: meter.orderedHistory, spectrum: ring,
                written: meter.writtenSamples
            ))
        }
        return frames
    }

    /// The script's own bands on the card's ring at a moment.
    static func scriptedRing(at time: Double) -> [AudioSpectrumFrame] {
        DictationScript.spectrumHistory(endingAt: time)
    }

    // MARK: - The views

    /// The recording card's size, in points.
    static var cardSize: CGSize {
        CGSize(width: HUDState.recordingWidth, height: HUDState.recordingHeight)
    }

    /// The two moments the black frames are compared at.
    static let moments: [Double] = [1.50, 6.96]

    /// Where the evidence is written, when the run asks for it.
    static var evidence: URL? {
        guard let path = ProcessInfo.processInfo.environment["DOT_VISUALIZER_EVIDENCE"] else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The recording card at one moment of the demonstration, on the black
    /// material.
    static func card(
        _ snapshot: VisualizerRedesignTests.Snapshot,
        _ visualizer: HUDVisualizer,
        time: Double
    ) -> some View {
        let size = cardSize
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.material = .black
        model.mode = .recording(elapsed: "0:07")
        model.cardSize = size
        model.visualizer = visualizer
        model.history = snapshot.history
        model.spectrumHistory = snapshot.spectrum
        model.ceiling = snapshot.ceiling
        model.level = snapshot.level
        model.phase = snapshot.phase
        model.time = time
        model.pulse = 0.25
        model.reveal = 1
        return HUDView(
            model: model,
            showsShadow: false,
            animated: false,
            actions: HUDPreview.previewActions
        )
        .frame(width: size.width, height: size.height)
    }

    /// The recording card in the Glass material, at one moment.
    static func glassCard(
        _ snapshot: VisualizerRedesignTests.Snapshot,
        time: Double
    ) -> some View {
        let size = cardSize
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.material = .glass
        model.mode = .recording(elapsed: "0:07")
        model.cardSize = size
        model.visualizer = .matrix
        model.history = snapshot.history
        model.spectrumHistory = snapshot.spectrum
        model.ceiling = snapshot.ceiling
        model.level = snapshot.level
        model.phase = snapshot.phase
        model.time = time
        model.pulse = 0.25
        model.reveal = 1
        return HUDView(
            model: model,
            showsShadow: false,
            animated: false,
            actions: HUDPreview.previewActions
        )
        .frame(width: size.width, height: size.height)
    }

    /// The card's own surface, which every render is drawn on.
    static func pane<Content: View>(_ content: Content) -> some View {
        ZStack {
            LinearGradient(
                colors: [HUDTheme.surfaceTop.opacity(0.95), HUDTheme.surfaceBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            content
        }
    }

    // MARK: - The renders

    /// Rasterises a view at twice the points, off every display.
    func rasterise(_ content: some View, size: CGSize) throws -> NSBitmapImageRep {
        try Self.rasterise(content, size: size, scale: Self.scale)
    }

    /// Rasterises a view and writes its PNG into the evidence directory.
    func write(_ bitmap: NSBitmapImageRep, named name: String, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]), "\(name) did not encode")
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        print(String(format: "EVIDENCE %@ %dx%d %@", name, bitmap.pixelsWide, bitmap.pixelsHigh, Self.hash(data)))
    }

    /// Renders a view, writes it, and returns the bitmap.
    @discardableResult
    func write(_ content: some View, size: CGSize, named name: String, to directory: URL) throws -> NSBitmapImageRep {
        let bitmap = try rasterise(content, size: size)
        try write(bitmap, named: name, to: directory)
        return bitmap
    }

    /// Writes a window-server capture into the evidence directory.
    func write(_ picture: WindowCapture.Pixels, named name: String, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        XCTAssertTrue(WindowCapture.write(picture, to: url), "\(name) was not written")
        print("EVIDENCE \(name) \(picture.width)x\(picture.height)")
    }

    /// The window server's picture of a view over a backdrop, off every display.
    func capture(_ backdrop: Color, of view: some View, size: CGSize) throws -> WindowCapture.Pixels {
        let content = ZStack {
            backdrop
            view
        }
        .frame(width: size.width, height: size.height)
        let window = WindowCapture.show(content, size: size)
        defer { WindowCapture.hide(window) }
        let picture = try XCTUnwrap(
            WindowCapture.capture(window),
            "the window server returned no picture of the window"
        )
        try WindowCapture.requireUsableCapture(picture)
        return picture
    }

    /// The colour of the pixel nearest a point, in sRGB.
    static func luminance(_ bitmap: NSBitmapImageRep, at point: (x: Double, y: Double), scale: Int) -> Double {
        let x = Int((point.x * Double(scale)).rounded())
        let y = Int((point.y * Double(scale)).rounded())
        guard x >= 0, x < bitmap.pixelsWide, y >= 0, y < bitmap.pixelsHigh,
              let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
        else { return 0 }
        return 0.2126 * colour.redComponent + 0.7152 * colour.greenComponent + 0.0722 * colour.blueComponent
    }

    /// The PNG bytes of a render.
    func PNG(_ bitmap: NSBitmapImageRep) throws -> Data {
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]), "the render did not encode")
    }

    /// The SHA-256 of some bytes.
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The file-name stem of a visualizer.
    static func slug(_ visualizer: HUDVisualizer) -> String {
        visualizer.title.lowercased().replacingOccurrences(of: " ", with: "-")
    }

    // MARK: - Evidence

    /// Writes the pictures a reviewer reads the grid from. Skipped unless
    /// `DOT_VISUALIZER_EVIDENCE` names a directory.
    func testEvidenceRenders() throws {
        guard let directory = Self.evidence else {
            throw XCTSkip("DOT_VISUALIZER_EVIDENCE is not set")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let canvas = Self.canvas
        func grid(_ time: Double) -> HUDWaveform {
            HUDWaveform(
                visualizer: .matrix,
                halfHeights: [],
                history: VisualizerTile.history(at: time),
                spectrumHistory: Self.scriptedRing(at: time),
                ceiling: 1
            )
        }
        for moment in Self.moments {
            let name = String(format: "matrix-black-t%.2f.png", moment)
            try write(Self.pane(grid(moment)), size: canvas, named: name, to: directory)
        }

        // The close-up: the canvas at twice the points, enlarged three times
        // without interpolation, so a dot's own edge is a square of pixels.
        let closeFrame = try rasterise(Self.pane(grid(Self.moments[1])), size: canvas)
        let closeUp = try Self.enlarge(closeFrame, times: 3)
        let closeData = try PNG(closeUp)
        try closeData.write(to: directory.appendingPathComponent("matrix-black-closeup-t6.96.png"), options: .atomic)
        print("EVIDENCE matrix-black-closeup-t6.96.png \(closeUp.pixelsWide)x\(closeUp.pixelsHigh) \(Self.hash(closeData))")
    }

    /// A bitmap enlarged by whole pixels, without interpolation.
    ///
    /// Nearest neighbour is the enlargement a reviewer reads a dot's edge on: every
    /// pixel of the frame becomes a square of the same colour, so the antialiasing
    /// of the drawn dot is visible as steps rather than smoothed away.
    ///
    /// - Parameters:
    ///   - bitmap: the frame to enlarge.
    ///   - times: how many pixels each pixel becomes on each side.
    /// - Returns: the enlarged frame.
    static func enlarge(_ bitmap: NSBitmapImageRep, times: Int) throws -> NSBitmapImageRep {
        let scale = max(1, times)
        let enlarged = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: bitmap.pixelsWide * scale,
            pixelsHigh: bitmap.pixelsHigh * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), "the close-up could not be allocated")
        enlarged.size = CGSize(
            width: bitmap.size.width * CGFloat(scale),
            height: bitmap.size.height * CGFloat(scale)
        )
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let colour = bitmap.colorAt(x: x, y: y) else { continue }
                for dy in 0..<scale {
                    for dx in 0..<scale {
                        enlarged.setColor(colour, atX: x * scale + dx, y: y * scale + dy)
                    }
                }
            }
        }
        return enlarged
    }

}

extension MatrixGridTests {
    /// Rasterises a view at a scale, off every display.
    ///
    /// The hosting view is never put in a window on a screen: it is laid out and
    /// asked to draw into a bitmap, so a render neither opens a window nor takes
    /// the focus from whoever is using the Mac.
    ///
    /// - Parameters:
    ///   - content: the view to draw.
    ///   - size: the canvas, in points.
    ///   - scale: the pixels per point of the render.
    /// - Returns: the render.
    static func rasterise(_ content: some View, size: CGSize, scale: Int) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let hosting = NSHostingView(
            rootView: content
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .dark)
                .environment(\.displayScale, CGFloat(scale))
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: .darkAqua)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try WindowCapture.requireRetinaBacking(window)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * scale,
            pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), "the render could not be allocated")
        bitmap.size = size
        if let data = bitmap.bitmapData {
            memset(data, 0, bitmap.bytesPerRow * bitmap.pixelsHigh)
        }
        hosting.cacheDisplay(in: NSRect(origin: .zero, size: size), to: bitmap)
        window.contentView = nil
        window.orderOut(nil)
        return bitmap
    }
}
