import AVFoundation
import CoreAudio
import XCTest

import DotCore
@testable import Dot

/// A device list is a question to the audio server, and the app may not ask it on
/// the thread a person is waiting on.
///
/// The cache starts filling itself on its own queue from the moment it exists, and
/// a reader only ever takes the last answer: the discovery runs on the queue, and
/// a menu refresh or a settings read never waits for it.
final class MicrophoneCatalogCacheTests: XCTestCase {
    @MainActor
    func testTheFirstReadRunsTheDiscoveryOffTheCallersThread() async {
        let cache = CatalogCache()
        await waitUntilLoaded(cache)

        XCTAssertGreaterThan(
            cache.readCount,
            0,
            "the cache never ran a discovery, so the thread it ran on says nothing"
        )
        XCTAssertFalse(
            cache.didReadOnMainThread,
            "the discovery ran on the thread that read the cache"
        )
    }

    @MainActor
    func testASecondReadDoesNotRunAnotherDiscovery() async {
        let cache = CatalogCache()
        await waitUntilLoaded(cache)
        _ = cache.snapshot()
        _ = cache.snapshot()
        XCTAssertEqual(
            cache.readCount,
            1,
            "a read after the first filled the cache ran the discovery again"
        )
    }

    /// The launch path's menu refresh and the settings device read do not wait
    /// for a first load that is still running.
    @MainActor
    func testTheMenuRefreshAndTheSettingsReadNeverWaitForTheFirstLoad() async {
        // A discovery as slow as an audio server that is busy.
        let slow = CatalogCache(discovery: {
            Thread.sleep(forTimeInterval: 0.5)
            return CatalogCache.Snapshot(
                devices: [MicrophoneDevice(uid: "desk-mic", name: "Desk mic")],
                defaultInputUID: "desk-mic"
            )
        })
        let previous = MicrophoneCatalog.cache
        MicrophoneCatalog.cache = slow
        defer { MicrophoneCatalog.cache = previous }

        let announced = expectation(description: "the first load was announced")
        announced.assertForOverFulfill = true
        let token = NotificationCenter.default.addObserver(
            forName: MicrophoneCatalog.didLoadNotification,
            object: slow,
            queue: .main
        ) { _ in announced.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }

        // What the menu refresh asks for.
        let menu = elapsed { _ = MicrophoneCatalog.devices() }
        // What the settings window asks for when it shows the device picker.
        let settings = elapsed { _ = MicrophoneCatalog.recordingDeviceUID(configured: nil) }
        print("BENCH catalog menuRead=\(Int(menu))ms settingsRead=\(Int(settings))ms with a 500 ms discovery")

        XCTAssertLessThanOrEqual(menu, 16, "the menu refresh waited \(Int(menu)) ms for the device list")
        XCTAssertLessThanOrEqual(settings, 16, "the settings read waited \(Int(settings)) ms for the device list")
        XCTAssertTrue(
            MicrophoneCatalog.devices().isEmpty,
            "the picker must offer the system default row alone until the list is known"
        )

        await fulfillment(of: [announced], timeout: 5)

        let loaded = slow.snapshot()
        XCTAssertTrue(loaded.isLoaded, "the load was announced before the cache was filled")
        XCTAssertEqual(loaded.devices.map(\.uid), ["desk-mic"])
        XCTAssertEqual(slow.readCount, 1, "the first load ran more than once")
        XCTAssertEqual(
            MicrophoneCatalog.recordingDeviceUID(configured: nil),
            "desk-mic",
            "the reader did not see the devices the announcement was for"
        )
    }

    func testTheListHoldsTheInputsTheSystemsDiscoverySessionReports() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let expected = session.devices.map { MicrophoneDevice(uid: $0.uniqueID, name: $0.localizedName) }
        let listed = CoreAudioInput.inputDevices()
        XCTAssertEqual(
            MicrophoneDirectory.offered(listed).sorted { $0.uid < $1.uid },
            MicrophoneDirectory.offered(expected.filter { device in
                !listed.contains { $0.uid == device.uid && $0.isAggregate }
            }).sorted { $0.uid < $1.uid }
        )
    }

    func testTheDefaultInputIsListedFirst() {
        let devices = ["a", "b", "c"].map { MicrophoneDevice(uid: $0, name: "Mic \($0)") }
        XCTAssertEqual(CatalogCache.defaultFirst(devices, defaultUID: "b").map(\.uid), ["b", "a", "c"])
        XCTAssertEqual(CatalogCache.defaultFirst(devices, defaultUID: nil).map(\.uid), ["a", "b", "c"])
        XCTAssertEqual(CatalogCache.defaultFirst(devices, defaultUID: "gone").map(\.uid), ["a", "b", "c"])
    }

    /// A private aggregate is seen by this process alone and plays nothing.
    @MainActor
    func testADeviceThatAppearsIsReadAgainOffTheMainThread() async throws {
        let cache = CatalogCache()
        await waitUntilLoaded(cache)
        let before = cache.readCount

        var device = AudioObjectID(kAudioObjectUnknown)
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: "dot-test-\(UUID().uuidString)",
            kAudioAggregateDeviceNameKey: "Dot test aggregate",
            kAudioAggregateDeviceIsPrivateKey: 1,
        ]
        XCTAssertEqual(AudioHardwareCreateAggregateDevice(description as CFDictionary, &device), noErr)
        defer { AudioHardwareDestroyAggregateDevice(device) }

        let deadline = Date().addingTimeInterval(10)
        while cache.readCount == before, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(cache.readCount, before, "a new device did not refresh the list")
        XCTAssertFalse(cache.didReadOnMainThread, "the list was read again on the main thread")
    }

    @MainActor
    private func elapsed(_ work: () -> Void) -> Double {
        let before = CACurrentMediaTime()
        work()
        return (CACurrentMediaTime() - before) * 1000
    }

    @MainActor
    private func waitUntilLoaded(_ cache: CatalogCache, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cache.snapshot().isLoaded, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(cache.snapshot().isLoaded, "the cache never finished its first load")
    }
}
