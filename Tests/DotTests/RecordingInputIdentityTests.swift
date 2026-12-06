@testable import Dot
import XCTest

/// The microphone a take is filed under when the engine runs on the system's
/// default-route aggregate, whose UID changes with every launch and rebuild.
final class RecordingInputIdentityTests: XCTestCase {
    private typealias Readback = RecordingInputIdentity.Readback

    private func microphone(_ readback: Readback) -> String? {
        RecordingInputIdentity.microphoneUID(for: readback)
    }

    func testTwoLaunchesOfTheDefaultRouteNameTheSameMicrophone() {
        let first = Readback(
            uid: "CADefaultDeviceAggregate-8193-0",
            isAggregate: true,
            inputMemberUIDs: ["BuiltInMicrophoneDevice"]
        )
        let second = Readback(
            uid: "CADefaultDeviceAggregate-1860-3",
            isAggregate: true,
            inputMemberUIDs: ["BuiltInMicrophoneDevice"]
        )
        XCTAssertEqual(microphone(first), "BuiltInMicrophoneDevice")
        XCTAssertEqual(microphone(second), microphone(first))
    }

    func testAPlainDeviceIsItsOwnIdentity() {
        XCTAssertEqual(
            microphone(Readback(uid: "BuiltInMicrophoneDevice", isAggregate: false)),
            "BuiltInMicrophoneDevice"
        )
    }

    /// An aggregate a person built in Audio MIDI Setup keeps its own UID.
    func testAPersonsAggregateIsNotLookedThrough() {
        let readback = Readback(
            uid: "~:AMS2_Aggregate:0",
            isAggregate: true,
            inputMemberUIDs: ["BuiltInMicrophoneDevice"]
        )
        XCTAssertEqual(microphone(readback), "~:AMS2_Aggregate:0")
    }

    /// The prefix alone is not the wrapper: the HAL has to call it an aggregate.
    func testThePrefixWithoutAnAggregateIsNotLookedThrough() {
        let readback = Readback(uid: "CADefaultDeviceAggregate-1-0", isAggregate: false)
        XCTAssertEqual(microphone(readback), "CADefaultDeviceAggregate-1-0")
    }

    func testAMemberListedTwiceIsOneMicrophone() {
        let readback = Readback(
            uid: "CADefaultDeviceAggregate-1-0",
            isAggregate: true,
            inputMemberUIDs: ["USBHeadset", "USBHeadset"]
        )
        XCTAssertEqual(microphone(readback), "USBHeadset")
    }

    /// A wrapper that names no single microphone teaches nothing: its own UID
    /// would be a calibration no later launch can find, and a mix of two
    /// microphones is neither of them.
    func testAWrapperWithNoSingleMicrophoneHasNoIdentity() {
        XCTAssertNil(microphone(Readback(
            uid: "CADefaultDeviceAggregate-1-0",
            isAggregate: true
        )))
        XCTAssertNil(
            microphone(Readback(
                uid: "CADefaultDeviceAggregate-1-0",
                isAggregate: true,
                inputMemberUIDs: ["BuiltInMicrophoneDevice", "AirPods"]
            )),
            "a wrapper whose tap can mix two microphones was filed under one"
        )
    }

    /// A member the HAL could not read may be a second microphone, so the
    /// other member is not taken for the only one.
    func testAnUnreadableMemberLeavesTheWrapperUnresolved() {
        typealias Read = RecordingInputIdentity.MemberRead
        let speaker = Read(hasInputStreams: false, uid: "AirPodsOutput")
        let microphone = Read(hasInputStreams: true, uid: "AirPodsInput")
        XCTAssertEqual(
            RecordingInputIdentity.inputMemberUIDs(from: [microphone, speaker]),
            ["AirPodsInput"]
        )
        XCTAssertEqual(
            RecordingInputIdentity.inputMemberUIDs(from: [microphone, Read(hasInputStreams: nil, uid: "X")]),
            [],
            "a member whose streams could not be read was taken for a speaker"
        )
        XCTAssertEqual(
            RecordingInputIdentity.inputMemberUIDs(from: [microphone, Read(hasInputStreams: true, uid: nil)]),
            [],
            "a recording member whose UID could not be read was dropped"
        )
        XCTAssertEqual(
            RecordingInputIdentity.inputMemberUIDs(from: [microphone, Read(hasInputStreams: false, uid: nil)]),
            ["AirPodsInput"],
            "a member with no input needs no UID"
        )
    }
}
