import AVFAudio
import DotAudioGuard
import XCTest

/// The guard against real AVFAudio exceptions, none of which needs a
/// microphone. Without the guard each of these raises through Swift.
final class AudioExceptionGuardTests: XCTestCase {
    private func assertException(
        _ body: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            let error = error as NSError
            XCTAssertEqual(error.domain, DotAudioGuardErrorDomain, file: file, line: line)
            XCTAssertEqual(
                error.userInfo[DotAudioGuardExceptionNameKey] as? String,
                "com.apple.coreaudio.avfaudio", file: file, line: line
            )
            XCTAssertFalse(error.localizedDescription.isEmpty, file: file, line: line)
        }
    }

    func testASecondTapOnOneBusComesBackAsAnError() throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        try DotGuardedAudio.installTap(on: mixer, bus: 0, bufferSize: 1024, format: nil) { _, _ in }
        assertException {
            try DotGuardedAudio.installTap(
                on: mixer, bus: 0, bufferSize: 1024, format: nil
            ) { _, _ in }
        }
        mixer.removeTap(onBus: 0)
    }

    func testPreparingAnEngineWithNoNodesComesBackAsAnError() {
        assertException { try DotGuardedAudio.prepare(AVAudioEngine()) }
    }

    func testStartingAnEngineWithNoNodesComesBackAsAnError() {
        assertException { try DotGuardedAudio.start(AVAudioEngine()) }
    }

    /// A dropped engine has to go: a reference the unwind left behind would
    /// keep its device open.
    func testAnEngineThatRaisedIsReleased() {
        weak var dropped: AVAudioEngine?
        weak var node: AVAudioMixerNode?
        autoreleasepool {
            let engine = AVAudioEngine()
            let mixer = AVAudioMixerNode()
            engine.attach(mixer)
            dropped = engine
            node = mixer
            try? DotGuardedAudio.installTap(on: mixer, bus: 0, bufferSize: 1024, format: nil) { _, _ in }
            try? DotGuardedAudio.installTap(on: mixer, bus: 0, bufferSize: 1024, format: nil) { _, _ in }
            mixer.removeTap(onBus: 0)
        }
        XCTAssertNil(dropped)
        XCTAssertNil(node)
    }
}
