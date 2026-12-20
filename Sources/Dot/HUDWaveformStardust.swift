import CoreGraphics
import DotCore
import Foundation

extension HUDWaveform {
    // MARK: - 04 Stardust

    /// The rules of the stardust: grains of light born at one point just inside
    /// the right edge and carried left with the record.
    ///
    /// Every tick of the voice writes one entry into the record: how far the
    /// dust born then opens, how far the silence line has dissolved, the
    /// timbre that tilts the stream, and the sibilance that lights a few
    /// grains. A grain is a pure function of the tick it was born on and its
    /// own age, hashed from that tick's absolute index, so it travels left at
    /// ``pointsPerSecond`` and nothing said later changes it. Only the birth
    /// point reads the voice of this moment.
    ///
    /// The opening is linear in decibels against the speaker's loud speech
    /// (``VoiceMeter/speechTop`` of each sample): 24 dB below it the dust is a
    /// line, soft speech opens it a little, ordinary speech about half, loud
    /// speech three quarters, and only 6 dB above loud speech fills the slot.
    /// In silence the stream closes to one beaded line.
    ///
    /// A calibrated take reads the meter's voice-anchored map, where loud speech
    /// is ``VoiceMeter/anchorSpeechTop`` of the way up the scale and
    /// ``VoiceMeter/windowSpanDB`` keeps the scale of the distance: the span is
    /// the map's gate-to-anchor distance per anchor speech position, so the same
    /// opening falls out of the same decibels below loud speech.
    enum Stardust {
        /// How fast the record scrolls left, in points a second, whatever the width.
        static let pointsPerSecond: Double = 110
        /// The record's advance per tick, in points.
        static let step: Double = pointsPerSecond / Waveform.sampleRate
        /// How far inside the right edge the dust is born, in points.
        static let birthInset: Double = 9
        /// The share of the width over which the stream fades in from the left edge.
        static let edgeFade: Double = 0.16
        /// The decibels the window of a device Dot has not heard spans.
        static let defaultSpanDB: Double = LevelScale.fixedWindow.topDBFS - LevelScale.fixedWindow.bottomDBFS
        /// How far below loud speech, in decibels, the dust is fully closed.
        static let closedBelowLoudDB: Double = 24
        /// The decibels over which the dust opens from closed to full.
        static let openingRangeDB: Double = 30
        /// The opening for a decibel share `u` is `u^openingExponent`.
        static let openingExponent: Double = 1.25

        private static let tickSeconds = 1 / Waveform.sampleRate
        private static func rate(_ seconds: Double) -> Double { 1 - exp(-tickSeconds / seconds) }
        private static let openAttack = rate(0.02)
        private static let openRelease = rate(0.14)
        private static let lineAttack = rate(0.06)
        private static let lineRelease = rate(0.25)
        private static let bandAttack = rate(0.03)
        private static let bandRelease = rate(0.12)
        private static let fluxFollow = rate(0.05)
        private static let timbreWindow = rate(2.5)
        private static let timbreFollow = rate(0.08)
        private static let timbreSettle = rate(0.3)

        /// The opening, `0...1`, for a meter position against the speaker's loud speech.
        ///
        /// Both are positions on the same scale, so their difference times the
        /// span the meter reports is the decibels below loud speech: the span is
        /// the window's width on an uncalibrated meter and the map's own secant
        /// on a calibrated one.
        static func opening(position: Double, speechTop: Double, spanDB: Double = defaultSpanDB) -> Double {
            let below = (position - speechTop) * spanDB
            let share = min(max((below + closedBelowLoudDB) / openingRangeDB, 0), 1)
            return pow(share, openingExponent)
        }

        /// The recorder's running state between ticks.
        struct Recorder {
            var open = 0.0
            var line = 0.0
            var bands = (0.0, 0.0, 0.0, 0.0, 0.0)
            var flux = 0.0
            var timbreMean = 0.0
            var timbreVariance = 0.02
            var timbre = 0.0
            var timbreSettled = 0.0
        }

        /// The voice as the stardust reads it, one entry per tick, oldest first.
        struct Record {
            /// How far the dust born on each tick opens, `0...1`.
            var open: [Double] = []
            /// How far the silence line has dissolved on each tick, `0...1`.
            var line: [Double] = []
            /// The whitened timbre of each tick; it tilts the stream up or down.
            var timbre: [Double] = []
            /// The sibilance of each tick, `0...1`; it lights a few grains.
            var glint: [Double] = []
            /// The absolute index of the newest entry plus one: the meter's
            /// `writtenSamples` when the entry was written.
            var written = 0
            var recorder = Recorder()
            /// How many full replays this record has made (one per broken continuity).
            var replays = 0
            /// The meter level of the newest entry, to tell a continued
            /// history from a new one that happens to be further along.
            var lastLevel = 0.0

            var count: Int { open.count }
        }

        /// Brings `record` up to the newest sample of the history.
        ///
        /// When `written` continues the record, only the samples written since
        /// the last call are recorded, so entries already written are never
        /// recomputed and the dust they gave birth to never changes. Any other
        /// history (a new take, a jump, a still render) is replayed whole.
        /// Every entry is causal: it reads its own tick and earlier ones only.
        static func update(
            history: [Double],
            speechTops: [Double],
            speechTop: Double,
            spectrum: [AudioSpectrumFrame],
            written: Int?,
            spanDB: Double = defaultSpanDB,
            capacity: Int = Waveform.historyLength,
            into record: inout Record
        ) {
            let count = history.count
            let newest = written ?? count
            let pending = newest - record.written
            var continues = written != nil && record.count > 0 && pending >= 0 && pending < count
            if continues, history[count - 1 - pending] != record.lastLevel {
                continues = false
            }
            let first: Int
            if continues {
                first = count - pending
            } else {
                record.open.removeAll(keepingCapacity: true)
                record.line.removeAll(keepingCapacity: true)
                record.timbre.removeAll(keepingCapacity: true)
                record.glint.removeAll(keepingCapacity: true)
                record.recorder = Recorder()
                record.replays += 1
                first = 0
            }
            record.written = newest
            guard first < count else { return }
            let perSampleTops = speechTops.count == count
            let spectrumOffset = spectrum.count - count
            var state = record.recorder
            var index = first
            while index < count {
                let top = perSampleTops ? speechTops[index] : speechTop
                let spectrumIndex = index + spectrumOffset
                let bands = spectrumIndex >= 0 && spectrumIndex < spectrum.count
                    ? spectrum[spectrumIndex].bands : AudioSpectrumFrame.zero.bands
                push(level: history[index], speechTop: top, spanDB: spanDB, bands: bands, state: &state, into: &record)
                index += 1
            }
            record.recorder = state
            record.lastLevel = history[count - 1]
            let excess = record.count - max(capacity, 1)
            if excess > 0 {
                record.open.removeFirst(excess)
                record.line.removeFirst(excess)
                record.timbre.removeFirst(excess)
                record.glint.removeFirst(excess)
            }
        }

        private static func push(
            level: Double,
            speechTop: Double,
            spanDB: Double,
            bands frame: (Double, Double, Double, Double, Double),
            state: inout Recorder,
            into record: inout Record
        ) {
            let range = VoiceMeter.speechTopRange
            let top = min(max(speechTop, range.lowerBound), range.upperBound)
            let position = LevelScale.position(perceptual: level)
            let loudness = position / top
            let gate = min(max(loudness / 0.25, 0), 1)

            var flux = 0.0
            func follow(_ value: inout Double, _ band: Double) {
                let goal = max(0, band) * gate
                let next = value + (goal - value) * (goal > value ? bandAttack : bandRelease)
                flux += max(0, next - value)
                value = next
            }
            follow(&state.bands.0, frame.0)
            follow(&state.bands.1, frame.1)
            follow(&state.bands.2, frame.2)
            follow(&state.bands.3, frame.3)
            follow(&state.bands.4, frame.4)
            state.flux += (min(max(flux * 8, 0), 1) - state.flux) * fluxFollow

            let opening = opening(position: position, speechTop: top, spanDB: spanDB)
            state.open += (opening - state.open) * (opening > state.open ? openAttack : openRelease)
            state.line += (opening - state.line) * (opening > state.line ? lineAttack : lineRelease)

            let b = state.bands
            let tilt = (b.0 + b.1) / 2 - (b.3 + b.4) / 2
            var goal = 0.0
            if loudness > 0.25 {
                state.timbreMean += (tilt - state.timbreMean) * timbreWindow
                let deviation = tilt - state.timbreMean
                state.timbreVariance += (deviation * deviation - state.timbreVariance) * timbreWindow
                goal = min(max(deviation / (state.timbreVariance + 0.002).squareRoot(), -2.5), 2.5)
            }
            state.timbre += (goal - state.timbre) * timbreFollow
            state.timbreSettled += (state.timbre - state.timbreSettled) * timbreSettle

            record.open.append(min(max(state.open * (1 + 0.15 * state.flux), 0), 1))
            record.line.append(state.line)
            record.timbre.append(state.timbreSettled)
            record.glint.append(min(max(b.0 * 2 + b.1 * 0.7, 0), 1) * gate)
        }

        /// The value of a series `age` ticks before the newest entry, between ticks linearly.
        static func sample(_ series: [Double], age: Double) -> Double {
            let last = series.count - 1
            guard last >= 0 else { return 0 }
            let position = Double(last) - max(0, age)
            guard position > 0 else { return series[0] }
            let lower = Int(position)
            let upper = min(lower + 1, last)
            let t = position - Double(lower)
            return series[lower] + (series[upper] - series[lower]) * t
        }

        // MARK: Grains

        /// One grain of dust, in points, ready to be splatted as light.
        struct Grain {
            var x: Double
            var y: Double
            /// The Gaussian core's radius.
            var core: Double
            var intensity: Double
            /// The Lorentzian halo's half width and weight.
            var halo: Double
            var haloWeight: Double
            /// How far from the centre the grain draws at all.
            var extent: Double
            /// The absolute tick the grain was born on, and its index within that tick.
            var tick: Int
            var index: Int
        }

        /// Where the dust is born on a canvas this wide.
        static func birthX(width: CGFloat) -> Double {
            Double(width) - birthInset
        }

        /// The half height the dust may open to on a canvas this tall.
        static func reach(forHeight height: CGFloat) -> Double {
            max(0, Double(height) / 2 - 2.5)
        }

        /// The centre line of the stream for an opening and a timbre.
        static func centre(height: CGFloat, open: Double, timbre: Double) -> Double {
            Double(height) / 2 + 0.08 * Double(height) * tanh(timbre) * open
        }

        /// Everything about one grain that its tick and index decide alone.
        ///
        /// None of it reads the voice, so it is the same in a replay and in a
        /// live record, and it is hashed once per tick instead of once per frame.
        struct GrainSeed {
            var speed = 0.0
            var lead = 0.0
            var scatter = 0.0
            var current = 0.0
            var inCurrent = false
            var wanderRate = 0.0
            var wanderSeed = 0.0
            var star = 0.0
            var weight = 0.0
            var twinkleRate = 0.0
            var twinklePhase = 0.0
            var glints = false
            var core = 0.0
            var halo = 0.0
            var haloWeight = 0.0
            var extent = 0.0
        }

        /// The seeds of the most recent ticks, kept in a ring keyed by tick.
        struct Seeds {
            static let ticks = 512
            /// The seeds kept per tick: as many as the fullest tick can birth.
            static let perTick = 24
            var grains: [GrainSeed] = []
            var tickAt: [Int] = []

            /// The slot of `tick`'s first grain, hashing the tick when the ring does not hold it.
            mutating func slot(_ tick: Int) -> Int {
                if tickAt.isEmpty {
                    grains = [GrainSeed](repeating: GrainSeed(), count: Seeds.ticks * Seeds.perTick)
                    tickAt = [Int](repeating: Int.min, count: Seeds.ticks)
                }
                let ring = ((tick % Seeds.ticks) + Seeds.ticks) % Seeds.ticks
                let base = ring * Seeds.perTick
                if tickAt[ring] != tick {
                    tickAt[ring] = tick
                    var j = 0
                    while j < Seeds.perTick {
                        grains[base + j] = Stardust.seed(tick: tick, index: j)
                        j += 1
                    }
                }
                return base
            }
        }

        /// The number of grains a tick with opening `a` births: 2 at rest and
        /// 24 at full open.
        ///
        /// A tick of silence still births two grains, which is the stream the
        /// card has always rested on. Above that the count climbs with the
        /// opening on a curve steeper than a straight line, so a syllable adds
        /// a visible crowd of grains while a whisper adds a few, and the
        /// fullest tick has more than one grain and a half the count it once
        /// had.
        static func grainCount(open a: Double) -> Int {
            2 + Int(22 * pow(a, 1.5))
        }

        /// The loudness of a tick with opening `a` before its age and birth
        /// fades.
        ///
        /// It is `0.45` at rest, as it has always been, and the `a^2` term
        /// makes a loud syllable brighter than a straight line would: full open
        /// draws at 1.50 rather than 1.00, so the dust of a loud moment carries
        /// its own light instead of waiting for its seeds' weights to make it
        /// visible.
        static func loudCoefficient(open a: Double) -> Double {
            0.45 + 0.55 * a + 0.50 * a * a
        }

        /// The hash above which a seed carries a glint.
        ///
        /// One seed in eight rather than one in fourteen: a glint is the grain
        /// that catches the sibilants of a word, and at the old share a short
        /// tick's handful of grains often held none.
        static func glintThreshold() -> Double {
            0.88
        }

        /// The brightness a glinting seed gains from the tick's sibilance.
        ///
        /// The sibilance is zero at rest, so the stream at rest is unchanged;
        /// on an `s` the glint carries six times the sibilance on top of itself
        /// instead of four, so the consonant shows as a sparkle rather than a
        /// slightly lighter grain.
        static func glintGain(_ sibilance: Double) -> Double {
            1 + 6 * sibilance
        }

        static func seed(tick: Int, index j: Int) -> GrainSeed {
            let seed = Double(tick) * 7.31 + Double(j) * 1.137
            let h1 = hash(seed + 1 * 0.173), h2 = hash(seed + 2 * 0.173)
            let z = hash(seed + 3 * 0.173)
            let lane = Int(hash(seed + 9 * 0.173) * 4)
            let along = Double(tick) * step
            let g2 = gaussianRadius(hash(seed + 10 * 0.173)) * cos(2 * Double.pi * hash(seed + 11 * 0.173))
            let halo = 0.8 + 0.9 * z
            return GrainSeed(
                speed: (0.94 + 0.12 * z) * step,
                lead: hash(seed + 5 * 0.173),
                scatter: min(max(gaussianRadius(h1) * cos(2 * Double.pi * h2), -2.6), 2.6),
                current: lane < 3 ? 2 * noise(along / (38 + 9 * Double(lane)) + 31 * Double(lane)) - 1 : 0,
                inCurrent: lane < 3,
                wanderRate: 0.7 + 0.9 * hash(seed + 12 * 0.173),
                wanderSeed: 97 * hash(seed + 13 * 0.173),
                star: min(4, exp(g2 - 0.6)),
                weight: 0.25 + z * z,
                twinkleRate: 1 + 2 * hash(seed + 6 * 0.173),
                twinklePhase: hash(seed + 7 * 0.173),
                glints: hash(seed + 8 * 0.173) > glintThreshold(),
                core: 0.18 + 0.22 * z,
                halo: halo,
                haloWeight: 0.08 + 0.06 * z,
                extent: max(1.5, halo * 2.6)
            )
        }

        /// Every grain on a canvas `width` by `height`, `phase` of the way into
        /// the newest tick.
        static func grains(
            record: Record,
            width: CGFloat,
            height: CGFloat,
            phase: Double,
            into grains: inout [Grain]
        ) {
            var seeds = Seeds()
            Stardust.grains(record: record, seeds: &seeds, width: width, height: height, phase: phase, into: &grains)
        }

        static func grains(
            record: Record,
            seeds: inout Seeds,
            width: CGFloat,
            height: CGFloat,
            phase: Double,
            into grains: inout [Grain]
        ) {
            grains.removeAll(keepingCapacity: true)
            let count = record.count
            guard count > 0, width > 0, height > 0 else { return }
            let w = Double(width), h = Double(height)
            let mid = h / 2
            let reach = reach(forHeight: height)
            let xb = birthX(width: width)
            let fraction = min(max(phase, 0), 1)
            let span = Int((w / (step * 0.94)).rounded(.up)) + 3
            let firstTick = record.written - count
            var i = max(0, count - span)
            while i < count {
                let a = unit(record.open[i])
                let tick = firstTick + i
                let ageTicks = Double(count - 1 - i) + fraction
                let ageSeconds = ageTicks / Waveform.sampleRate
                let grainCount = Stardust.grainCount(open: a)
                let cy = mid + 0.08 * h * tanh(record.timbre[i]) * a
                let spread = 0.25 + 0.85 * reach * pow(a, 1.1)
                let glint = Stardust.glintGain(record.glint[i])
                let opening = 1 - exp(-ageSeconds / 0.14)
                let ageFade = 0.6 + 0.4 * exp(-ageSeconds / 1.2)
                let birth = smoothstep(ageSeconds / 0.1)
                let loud = Stardust.loudCoefficient(open: a) * ageFade * birth
                let drift = a * ageSeconds
                let wanderReach = (0.25 + 1.4 * a) * 0.9
                let twinkleScale = 0.8 + 0.6 * a
                let currentScale = spread * 0.8
                let scatterScale = 0.18 + 0.08 * spread
                let base = seeds.slot(tick)
                var j = 0
                while j < grainCount {
                    let seed = seeds.grains[base + j]
                    j += 1
                    let x = xb - (ageTicks + seed.lead) * seed.speed
                    if x < -4 || x > w + 4 { continue }
                    let g = seed.scatter
                    var offset: Double
                    if seed.inCurrent {
                        offset = currentScale * seed.current + g * scatterScale + g * 0.8 * drift
                    } else {
                        offset = spread * g * 0.42 + g * 2.2 * drift
                    }
                    offset += wanderReach * (2 * noise(ageSeconds * seed.wanderRate + seed.wanderSeed) - 1)
                    offset *= opening
                    let y = cy + offset
                    let edge = smoothstep((h / 2 - 0.6 - abs(y - mid)) / 2.2)
                    var intensity = loud * fade(x / w) * edge * seed.star * seed.weight
                    intensity *= 0.55 + 0.45 * sin(2 * Double.pi * (ageSeconds * seed.twinkleRate * twinkleScale + seed.twinklePhase))
                    if seed.glints { intensity *= glint }
                    if intensity < 0.01 { continue }
                    grains.append(Grain(
                        x: x,
                        y: y,
                        core: seed.core,
                        intensity: intensity * 3.2,
                        halo: seed.halo,
                        haloWeight: seed.haloWeight,
                        extent: seed.extent,
                        tick: tick,
                        index: j - 1
                    ))
                }
                i += 1
            }
        }

        // MARK: Spine, nebula and the birth point

        /// What the tone pass adds at one column: the silence line and the
        /// soft nebula behind the grains.
        struct Column {
            /// The line's centre, in points from the top.
            var centre: Double
            /// The silence line's brightness; it breaks into beads and goes as the voice opens.
            var line: Double
            /// The nebula's brightness and its Gaussian width, in points.
            var nebula: Double
            var nebulaWidth: Double
        }

        /// The columns at `x` positions `(column + 0.5) / resolution`.
        static func columns(
            record: Record,
            width: CGFloat,
            height: CGFloat,
            phase: Double,
            reduceMotion: Bool,
            resolution: Double,
            into columns: inout [Column]
        ) {
            columns.removeAll(keepingCapacity: true)
            guard record.count > 0, width > 0 else { return }
            let w = Double(width)
            let reach = reach(forHeight: height)
            let xb = birthX(width: width)
            let fraction = reduceMotion ? 0 : min(max(phase, 0), 1)
            let perPoint = max(resolution, 0.25)
            let count = Int((w * perPoint).rounded(.up))
            let head = (Double(record.written) + fraction) * step - xb
            columns.reserveCapacity(count)
            var index = 0
            let last = record.count - 1
            let mid = Double(height) / 2, tilt = 0.08 * Double(height)
            record.open.withUnsafeBufferPointer { open in
            record.line.withUnsafeBufferPointer { lines in
            record.timbre.withUnsafeBufferPointer { timbres in
                while index < count {
                    let x = (Double(index) + 0.5) / perPoint
                    index += 1
                    let age = reduceMotion ? 0 : (xb - x) / step - fraction
                    // `sample(_:age:)` for the three series at once.
                    let position = Double(last) - (age > 0 ? age : 0)
                    var lower = 0, upper = 0, t = 0.0
                    if position > 0 {
                        lower = Int(position)
                        upper = lower < last ? lower + 1 : last
                        t = position - Double(lower)
                    }
                    let a = unit(open[lower] + (open[upper] - open[lower]) * t)
                    let dissolved = unit(lines[lower] + (lines[upper] - lines[lower]) * t)
                    let timbre = timbres[lower] + (timbres[upper] - timbres[lower]) * t
                    let tip = smoothstep((xb - x) / 4)
                    let edge = fade(x / w)
                    let along = reduceMotion ? x : head + x
                    let k = smoothstep(dissolved / 0.3)
                    let bead = 0.6 * noise(along / 2.6) + 0.4 * noise(along / 6.5 + 50)
                    let closed = 1 - k
                    let line = 0.55 * tip * edge * closed * closed.squareRoot()
                        * smoothstep((bead - (1.25 * k - 0.15)) / 0.1)
                    columns.append(Column(
                        centre: mid + tilt * tanh(timbre) * a,
                        line: line,
                        nebula: 0.75 * a * tip * edge,
                        nebulaWidth: 0.6 + 0.5 * (0.25 + 0.85 * reach * pow(a, 1.1))
                    ))
                }
            }
            }
            }
        }

        /// The birth point: where it is, how bright, and how wide its glow.
        /// It is the one part of the picture that reads the voice of this moment.
        struct Emitter {
            var x: Double
            var y: Double
            var strength: Double
            var width: Double
        }

        static func emitter(record: Record, width: CGFloat, height: CGFloat) -> Emitter {
            let now = record.open.last.map { min(max($0, 0), 1) } ?? 0
            let timbre = record.timbre.last ?? 0
            return Emitter(
                x: birthX(width: width),
                y: centre(height: height, open: now, timbre: timbre),
                strength: 0.2 + 2.2 * now,
                width: 1.2 + 1.8 * now
            )
        }

        /// The fade in from the left edge.
        @_transparent
        static func fade(_ u: Double) -> Double {
            smoothstep(u / edgeFade)
        }

        /// A hash of one number to `0..<1`, the same one the site's prototype uses.
        @_transparent
        static func hash(_ n: Double) -> Double {
            let x = sin(n * 12.9898 + 78.233) * 43758.5453
            return x - x.rounded(.down)
        }

        /// The radius of a Box-Muller pair for a uniform `u` in `0..<1`. The
        /// hash can land within `1e-6` of one, where the logarithm turns
        /// positive, so the argument is held at or below one.
        @_transparent
        static func gaussianRadius(_ u: Double) -> Double {
            (-2 * log(min(u + 1e-6, 1))).squareRoot()
        }

        /// Smooth value noise along one axis.
        @_transparent
        static func noise(_ t: Double) -> Double {
            let i = t.rounded(.down)
            let f = t - i
            let u = f * f * (3 - 2 * f)
            let a = hash(i)
            return a + (hash(i + 1) - a) * u
        }

        @_transparent
        static func smoothstep(_ x: Double) -> Double {
            let t = unit(x)
            return t * t * (3 - 2 * t)
        }

        /// `x` held to `0...1`. The generic `min`/`max` pair is not specialised
        /// in Debug builds, where these loops run in the frame-budget tests.
        @_transparent
        static func unit(_ x: Double) -> Double {
            x < 0 ? 0 : (x > 1 ? 1 : x)
        }
    }
}
