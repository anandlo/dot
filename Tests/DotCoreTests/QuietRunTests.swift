import XCTest

@testable import DotCore

/// A square wave, whose every frame measures exactly `dbfs`.
private func tone(milliseconds: Int, dbfs: Double) -> [Int16] {
    let amplitude = Int16((32_768 * pow(10, dbfs / 20)).rounded())
    return (0..<16 * milliseconds).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
}

private func zeros(milliseconds: Int) -> [Int16] {
    [Int16](repeating: 0, count: 16 * milliseconds)
}

private func heard(_ parts: [Int16]...) -> QuietRun {
    var run = QuietRun()
    for part in parts { run.add(part) }
    return run
}

final class QuietRunTests: XCTestCase {
    private let room = -50.0
    private let speech = -30.0

    func testAPauseIsAsLongAsTheTimeSinceTheLastWord() {
        let run = heard(
            tone(milliseconds: 200, dbfs: room),
            tone(milliseconds: 400, dbfs: speech),
            tone(milliseconds: 250, dbfs: room)
        )
        XCTAssertEqual(run.quietFrames, 25)
    }

    func testAWordEndsTheRunAtOnce() {
        let run = heard(tone(milliseconds: 500, dbfs: room), tone(milliseconds: 10, dbfs: speech))
        XCTAssertEqual(run.quietFrames, 0)
    }

    func testSpeechWithoutAPauseIsNotQuietAlthoughItIsAllThatWasHeard() {
        var run = QuietRun()
        for syllable in 0..<20 {
            run.add(tone(milliseconds: 90, dbfs: syllable.isMultiple(of: 2) ? -28 : -36))
        }
        XCTAssertLessThan(run.quietFrames, InputHandover.nextQuietFrames)
    }

    func testTheSilenceOfAMicrophonePoweringUpDoesNotSetTheFloor() {
        let run = heard(zeros(milliseconds: 170), tone(milliseconds: 600, dbfs: room))
        XCTAssertTrue(run.hasSound)
        XCTAssertGreaterThanOrEqual(run.quietFrames, 50, "the room at -50 dBFS is this take's quiet")
    }

    func testAGatedPauseIsQuiet() {
        let run = heard(tone(milliseconds: 100, dbfs: room), tone(milliseconds: 300, dbfs: speech), zeros(milliseconds: 200))
        XCTAssertEqual(run.quietFrames, 20)
        XCTAssertEqual(run.zeroFrames, 20)
    }

    func testANearlySilentFloorDoesNotMakeEveryBreathASound() {
        let run = heard(tone(milliseconds: 200, dbfs: -84), tone(milliseconds: 200, dbfs: -62))
        XCTAssertEqual(run.quietFrames, 31, "the first nine frames come before the first floor")
    }

    func testAnInputThatSendsOnlyZerosHasNoSound() {
        XCTAssertFalse(heard(zeros(milliseconds: 6000)).hasSound)
    }

    func testSoundEndsTheCountOfZeros() {
        let run = heard(zeros(milliseconds: 490), tone(milliseconds: 10, dbfs: room), zeros(milliseconds: 20))
        XCTAssertEqual(run.zeroFrames, 2)
    }

    func testTheResultDoesNotDependOnTheSizeOfTheBlocks() {
        let take = zeros(milliseconds: 170) + tone(milliseconds: 333, dbfs: speech) + tone(milliseconds: 287, dbfs: room)
        let whole = heard(take)
        for size in [1, 37, 160, 341, 1600] {
            var parts = QuietRun()
            for start in stride(from: 0, to: take.count, by: size) {
                parts.add(take[start..<min(take.count, start + size)])
            }
            XCTAssertEqual(parts.quietFrames, whole.quietFrames, "blocks of \(size)")
            XCTAssertEqual(parts.zeroFrames, whole.zeroFrames, "blocks of \(size)")
        }
    }
}

final class InputHandoverTests: XCTestCase {
    private let spoken = tone(milliseconds: 300, dbfs: -30)
    private func room(_ milliseconds: Int) -> [Int16] { tone(milliseconds: milliseconds, dbfs: -50) }

    func testTheTakeMovesInAPauseBothInputsHear() {
        let current = heard(room(100), spoken, room(300)), next = heard(room(100), spoken, room(150))
        XCTAssertTrue(InputHandover.isDue(current: current, next: next))
    }

    func testAPauseTooShortOnEitherSideKeepsTheTakeWhereItIs() {
        let long = heard(room(100), spoken, room(600))
        XCTAssertFalse(InputHandover.isDue(current: heard(room(100), spoken, room(290)), next: long))
        XCTAssertFalse(InputHandover.isDue(current: long, next: heard(room(100), spoken, room(140))))
    }

    func testAnInputThatSendsBlocksOfZerosNeverTakesOver() {
        let current = heard(room(100), spoken, room(2000))
        XCTAssertFalse(InputHandover.isDue(current: current, next: heard(zeros(milliseconds: 3000))))
        XCTAssertFalse(InputHandover.isDue(current: current, next: QuietRun()))
    }

    func testADeadMicrophoneIsLeftAtOnceEvenInTheMiddleOfAWord() {
        XCTAssertTrue(InputHandover.isDue(current: heard(room(200), zeros(milliseconds: 500)), next: heard(room(100), spoken)))
        XCTAssertFalse(InputHandover.isDue(current: heard(room(200), zeros(milliseconds: 490)), next: heard(room(100), spoken)))
    }

    func testTwoDeadInputsChangeNothing() {
        let dead = heard(room(200), zeros(milliseconds: 800))
        XCTAssertFalse(InputHandover.isDue(current: dead, next: dead))
    }

    /// The reason for the rule: whatever the lag, up to the pause's own length,
    /// the stretch that is played twice or left out holds no sound of the voice.
    func testNoWordIsRepeatedOrLostForAnyLagTheQuietLengthsCover() {
        var random = SystemRandomNumberGenerator()
        for lag in stride(from: -150, through: 300, by: 10) {
            var voice: [Int16] = [], isWord: [Bool] = []
            while voice.count < 16 * 20_000 {
                let word = Int.random(in: 6...60, using: &random) * 10, pause = Int.random(in: 3...80, using: &random) * 10
                voice += tone(milliseconds: word, dbfs: Double.random(in: -40 ... -25, using: &random)) + room(pause)
                isWord += Array(repeating: true, count: 16 * word) + Array(repeating: false, count: 16 * pause)
            }
            var current = QuietRun(), next = QuietRun()
            current.add(room(100)); next.add(room(100))
            let shift = 16 * lag, start = 16 * 1000
            current.add(voice[..<start]); next.add(voice[..<(start - shift)])
            for now in stride(from: start, to: voice.count - 16 * 1000, by: 1600) {
                if InputHandover.isDue(current: current, next: next) {
                    let stretch = lag >= 0 ? (now - shift)..<now : now..<(now - shift)
                    XCTAssertFalse(isWord[stretch].contains(true), "a word was touched at a lag of \(lag) ms")
                    break
                }
                current.add(voice[now..<(now + 1600)])
                next.add(voice[(now - shift)..<(now + 1600 - shift)])
            }
        }
    }
}
