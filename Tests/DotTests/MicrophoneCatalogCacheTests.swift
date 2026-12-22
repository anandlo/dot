import AVFoundation
import CoreAudio
import os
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

    func testTheListHoldsTheInputsTheSystemsDiscoverySessionReports() throws {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let aggregates = [kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate]
        let expected = session.devices.map {
            MicrophoneDevice(
                uid: $0.uniqueID,
                name: $0.localizedName,
                isAggregate: aggregates.contains(UInt32(bitPattern: $0.transportType))
            )
        }
        let listed = try XCTUnwrap(CoreAudioInput.inputDevices()).devices
        XCTAssertEqual(
            MicrophoneDirectory.offered(listed).sorted { $0.uid < $1.uid },
            MicrophoneDirectory.offered(expected).sorted { $0.uid < $1.uid }
        )
    }

    /// A recording refuses a configured microphone the cache does not list, so a
    /// read the HAL refused must not empty the list.
    @MainActor
    func testAFailedReadKeepsTheLastListAndIsAskedAgain() async throws {
        let answers = OSAllocatedUnfairLock<[CatalogCache.Snapshot?]>(initialState: [
            CatalogCache.Snapshot(devices: [MicrophoneDevice(uid: "desk", name: "Desk mic")]),
            nil,
            CatalogCache.Snapshot(devices: [MicrophoneDevice(uid: "head", name: "Headset")]),
        ])
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let held = DispatchSemaphore(value: 0)
        let cache = CatalogCache(retryDelay: 0.01, discovery: {
            let count = asked.withLock { $0 += 1; return $0 }
            if count == 3 { held.wait() }
            return answers.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
        })
        await waitUntilLoaded(cache)
        cache.debugRefresh()
        try await wait(for: "the retry") { asked.withLock { $0 } == 3 }
        XCTAssertEqual(cache.snapshot().devices.map(\.uid), ["desk"], "a failed read emptied the list")
        held.signal()
        try await wait(for: "the retried list") { cache.snapshot().devices.map(\.uid) == ["head"] }
    }

    /// An input with no readable UID keeps the last list for two reads; the third
    /// is taken as it is, so one broken device cannot freeze the list.
    @MainActor
    func testAnIncompleteReadReplacesTheListOnlyAtTheThirdRead() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let held = DispatchSemaphore(value: 0)
        let cache = CatalogCache(retryDelay: 0.01, discovery: {
            let count = asked.withLock { $0 += 1; return $0 }
            if count == 1 {
                return CatalogCache.Snapshot(devices: [
                    MicrophoneDevice(uid: "desk", name: "Desk mic"),
                    MicrophoneDevice(uid: "head", name: "Headset"),
                ])
            }
            if count == 4 { held.wait() }
            return CatalogCache.Snapshot(
                devices: [MicrophoneDevice(uid: "desk", name: "Desk mic")],
                isComplete: false
            )
        })
        await waitUntilLoaded(cache)
        cache.debugRefresh()
        try await wait(for: "the third incomplete read") { asked.withLock { $0 } == 4 }
        XCTAssertEqual(cache.snapshot().devices.map(\.uid), ["desk", "head"])
        held.signal()
        try await wait(for: "the accepted list") { cache.snapshot().devices.map(\.uid) == ["desk"] }
    }

    /// The first read has no earlier answer to keep, so the list stays loading.
    @MainActor
    func testAFailedFirstReadIsNotReportedAsNoDevices() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let held = DispatchSemaphore(value: 0)
        let cache = CatalogCache(retryDelay: 0.01, discovery: {
            let count = asked.withLock { $0 += 1; return $0 }
            if count == 1 { return nil }
            held.wait()
            return CatalogCache.Snapshot(devices: [MicrophoneDevice(uid: "desk", name: "Desk mic")])
        })
        try await wait(for: "the retry") { asked.withLock { $0 } == 2 }
        XCTAssertFalse(cache.snapshot().isLoaded)
        held.signal()
        await waitUntilLoaded(cache)
        XCTAssertEqual(cache.snapshot().devices.map(\.uid), ["desk"])
    }

    func testTheDefaultInputIsListedFirst() {
        let devices = ["a", "b", "c"].map { MicrophoneDevice(uid: $0, name: "Mic \($0)") }
        XCTAssertEqual(CatalogCache.defaultFirst(devices, defaultUID: "b").map(\.uid), ["b", "a", "c"])
        XCTAssertEqual(CatalogCache.defaultFirst(devices, defaultUID: nil).map(\.uid), ["a", "b", "c"])
        XCTAssertEqual(CatalogCache.defaultFirst(devices, defaultUID: "gone").map(\.uid), ["a", "b", "c"])
    }

    /// A private aggregate is seen by this process alone and plays nothing.
    ///
    /// Its removal is asynchronous, so the test waits for it: a late event would
    /// reach the live cache of the next test.
    @MainActor
    func testADeviceThatAppearsOrLeavesIsReadAgainOffTheMainThread() async throws {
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
        try await wait(for: "the new device") { cache.readCount > before }
        let present = cache.readCount

        XCTAssertEqual(AudioHardwareDestroyAggregateDevice(device), noErr)
        try await wait(for: "the removal") { cache.readCount > present }
        XCTAssertFalse(cache.didReadOnMainThread, "the list was read again on the main thread")
    }

    @MainActor
    private func wait(for what: String, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !done(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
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
