import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import QuartzCore
import os

/// The real-time destination of the direct path's input.
///
/// The callback copies each input block into one or more preallocated slots and
/// hands them to a consumer on another queue. Two counting semaphores keep the
/// slots apart: `free` counts slots the producer may fill, `filled` counts slots
/// the consumer may read. A slot holds the smallest buffer the device reports,
/// and the ring holds at least two seconds of that buffer, so a loaded machine
/// can pause the consumer without losing words. A device block larger than one
/// slot is split over several slots, all of them taken before a sample is
/// copied. Each index has one owner, so the IO thread takes no lock, allocates
/// nothing, logs nothing and touches no actor or Objective-C object.
///
/// `@unchecked Sendable` because the ring is shared by the device's IO thread
/// and the consumer queue; the semaphores order every slot access.
///
/// Memory: `slotFrames * slotCount * channelCount * 4` bytes, which is at
/// least two seconds of the format: 384,000 bytes per channel at 48 kHz
/// (376 KiB mono, 752 KiB stereo), independent of the device's buffer size.
final class DirectSampleRing: AudioInputSink, @unchecked Sendable {
    static let minimumBufferedSeconds = 2.0

    let sampleRate: Double
    let channelCount: Int
    let isInterleaved: Bool
    let slotFrames: Int
    let slotCount: Int

    private let slotSampleCapacity: Int
    private let slots: UnsafeMutablePointer<Float>
    private let slotFrameCounts: UnsafeMutablePointer<Int>
    private let free: DispatchSemaphore
    private let filled: DispatchSemaphore

    /// The next slot the producer may write. Written only by the IO thread.
    private var writeSlot = 0
    /// The next slot the consumer may read. Written only by the consumer.
    private var readSlot = 0

    /// When the first accepted block arrived, in media time.
    ///
    /// Written only by the IO thread and read by the consumer after a `filled`
    /// wait, or after the IOProc is stopped and destroyed.
    private(set) var firstCallbackAt: TimeInterval = 0
    /// Blocks dropped because the ring had no free slots.
    private(set) var droppedBlocks = 0
    /// Frames dropped with those blocks.
    private(set) var droppedFrames = 0

    init(format: AVAudioFormat, slotFrames: Int) {
        sampleRate = format.sampleRate
        channelCount = max(1, Int(format.channelCount))
        isInterleaved = format.isInterleaved
        let framesPerSlot = max(1, slotFrames)
        self.slotFrames = framesPerSlot
        let needed = Self.minimumBufferedSeconds * format.sampleRate / Double(framesPerSlot)
        let count = max(1, Int(needed.rounded(.up)))
        self.slotCount = count
        slotSampleCapacity = framesPerSlot * channelCount
        let totalSamples = count * slotSampleCapacity
        slots = UnsafeMutablePointer<Float>.allocate(capacity: totalSamples)
        slots.initialize(repeating: 0, count: totalSamples)
        slotFrameCounts = UnsafeMutablePointer<Int>.allocate(capacity: count)
        slotFrameCounts.initialize(repeating: 0, count: count)
        // libdispatch traps when a semaphore is released past its initial value,
        // so `free` starts empty and every slot is signalled by hand: a ring
        // that dies with undelivered blocks never over-releases it.
        free = DispatchSemaphore(value: 0)
        filled = DispatchSemaphore(value: 0)
        for _ in 0..<count { free.signal() }
    }

    deinit {
        slots.deallocate()
        slotFrameCounts.deallocate()
    }

    /// Called with the IOProc stopped before its first callback, so a restart
    /// cannot see the previous start's time.
    func resetStartTimes() {
        firstCallbackAt = 0
    }

    /// Counts last for the take, including across a restart that keeps the ring.
    func resetDropsForTake() {
        droppedBlocks = 0
        droppedFrames = 0
    }

    /// A late callback of the previous take must not enter the next one.
    func discardAvailableBlocks() {
        while takeAvailableBlock() {
            discardNextBlock()
        }
    }

    func waitForBlock(timeout: DispatchTime) -> Bool {
        filled.wait(timeout: timeout) == .success
    }

    func takeAvailableBlock() -> Bool {
        filled.wait(timeout: .now()) == .success
    }

    /// The caller has already acquired the matching `filled` signal.
    func processNextBlock(_ body: (UnsafePointer<Float>, Int) -> Void) {
        let slot = readSlot
        let frames = slotFrameCounts[slot]
        body(UnsafePointer(slots + slot * slotSampleCapacity), frames)
        readSlot = (slot + 1) % slotCount
        free.signal()
    }

    func discardNextBlock() {
        readSlot = (readSlot + 1) % slotCount
        free.signal()
    }

    /// Runs on the device's IO thread. A block that does not fit, or whose
    /// layout is not the ring's format, is dropped whole and counted.
    func write(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let bufferCount = list.count
        guard bufferCount > 0 else {
            droppedBlocks += 1
            return
        }
        let channels = channelCount
        let floatSize = MemoryLayout<Float>.size
        var frames = 0
        var planar = false
        if bufferCount == 1 {
            guard list[0].mData != nil else {
                droppedBlocks += 1
                return
            }
            let bufferChannels = Int(list[0].mNumberChannels)
            let effective = bufferChannels > 0 ? bufferChannels : channels
            if channels == 1 {
                frames = Int(list[0].mDataByteSize) / floatSize
            } else if effective == channels {
                frames = Int(list[0].mDataByteSize) / (floatSize * channels)
            } else {
                droppedBlocks += 1
                return
            }
        } else if bufferCount == channels {
            for channel in 0..<channels where list[channel].mData == nil {
                droppedBlocks += 1
                return
            }
            frames = Int(list[0].mDataByteSize) / floatSize
            planar = true
        } else {
            droppedBlocks += 1
            return
        }
        guard frames > 0 else { return }
        let framesPerSlot = slotFrames
        let neededSlots = (frames + framesPerSlot - 1) / framesPerSlot
        guard neededSlots <= slotCount else {
            droppedBlocks += 1
            droppedFrames += frames
            return
        }

        // Take every slot the block needs or none: a partial block would put a
        // frame in the take that never came from the device as a block.
        var taken = 0
        while taken < neededSlots {
            if free.wait(timeout: .now()) == .success {
                taken += 1
            } else {
                break
            }
        }
        guard taken == neededSlots else {
            for _ in 0..<taken { free.signal() }
            droppedBlocks += 1
            droppedFrames += frames
            return
        }

        let startSlot = writeSlot
        var frameOffset = 0
        for count in 0..<neededSlots {
            let chunk = min(framesPerSlot, frames - frameOffset)
            let slot = (startSlot + count) % slotCount
            slotFrameCounts[slot] = chunk
            let destination = slots + slot * slotSampleCapacity
            if planar {
                for channel in 0..<channels {
                    guard let data = list[channel].mData else { continue }
                    let source = data.assumingMemoryBound(to: Float.self)
                    for frame in 0..<chunk {
                        destination[frame * channels + channel] = source[frameOffset + frame]
                    }
                }
            } else {
                guard let data = list[0].mData else { continue }
                let source = data.assumingMemoryBound(to: Float.self)
                for frame in 0..<chunk {
                    let base = (frameOffset + frame) * channels
                    for channel in 0..<channels {
                        destination[frame * channels + channel] = source[base + channel]
                    }
                }
            }
            frameOffset += chunk
        }
        writeSlot = (startSlot + neededSlots) % slotCount

        let now = CACurrentMediaTime()
        if firstCallbackAt == 0 { firstCallbackAt = now }
        for _ in 0..<neededSlots { filled.signal() }
    }
}

/// Rings whose IOProc could not be destroyed stay alive for the process, so a
/// late callback never writes into freed storage.
enum AbandonedAudioStorage {
    private static let rings = OSAllocatedUnfairLock(initialState: [DirectSampleRing]())

    static func retain(_ ring: DirectSampleRing) {
        rings.withLock { $0.append(ring) }
    }

    static var count: Int {
        rings.withLock { $0.count }
    }
}
