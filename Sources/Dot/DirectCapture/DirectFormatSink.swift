import AudioToolbox
import CoreAudio
import Foundation

/// Converts a device's own linear PCM input into Float32 planar frames for
/// ``DirectSampleRing``.
///
/// The IO thread calls ``write(_:)``: every buffer the device can deliver fits
/// in the scratch allocated here, so no allocation, lock, log or Objective-C
/// call happens on that thread. Float32 planar input with the ring's channel
/// count goes straight into the ring.
final class DirectFormatSink: AudioInputSink, @unchecked Sendable {
    private let ring: DirectSampleRing
    private let channels: Int
    private let planar: Bool
    private let isFloat: Bool
    private let bits: Int
    private let scratch: UnsafeMutablePointer<Float>
    private let scratchFrames: Int
    private let sealed = AtomicFlag()
    private let delivered = AtomicFlag()

    /// Callbacks dropped before the ring because their layout or size does not
    /// fit. Written only by the IO thread, read once the IOProc is stopped.
    private(set) var droppedBlocks = 0
    private(set) var droppedFrames = 0

    /// Whether the device has delivered a callback this sink can read.
    var hasDelivered: Bool { delivered.isSet }

    /// Drops every later callback: the device no longer delivers `native`.
    func seal() { sealed.set() }

    init(native: AudioStreamBasicDescription, ring: DirectSampleRing) {
        self.ring = ring
        self.channels = max(1, Int(native.mChannelsPerFrame))
        self.planar = native.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        self.isFloat = native.mFormatFlags & kAudioFormatFlagIsFloat != 0
        self.bits = Int(native.mBitsPerChannel)
        // Half a second at the device's rate holds any normal IOProc block.
        let estimated = max(8_192, Int((native.mSampleRate * 0.5).rounded(.up)))
        self.scratchFrames = estimated
        self.scratch = UnsafeMutablePointer<Float>.allocate(capacity: estimated * channels)
        self.scratch.initialize(repeating: 0, count: estimated * channels)
    }

    deinit {
        scratch.deallocate()
    }

    var canWriteDirectly: Bool {
        isFloat && planar
    }

    func write(_ input: UnsafePointer<AudioBufferList>) {
        guard !sealed.isSet else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let bufferCount = list.count
        guard bufferCount > 0 else {
            drop()
            return
        }
        let bytes = max(2, bits / 8)
        let bytesPerFrame = planar ? bytes : bytes * channels
        guard bytesPerFrame > 0 else {
            drop()
            return
        }

        let frames: Int
        if planar {
            guard bufferCount >= channels, list[0].mData != nil else {
                drop()
                return
            }
            frames = Int(list[0].mDataByteSize) / bytes
        } else {
            guard list[0].mData != nil else {
                drop()
                return
            }
            frames = Int(list[0].mDataByteSize) / bytesPerFrame
        }
        guard frames > 0 else {
            drop()
            return
        }
        // Every callback, including the direct planar fast path, is bounded by
        // the scratch: a larger block is dropped whole and counted.
        guard frames <= scratchFrames else {
            drop(frames: frames)
            return
        }
        // Before the ring, whose consumer wakes the start that reads this.
        delivered.set()
        if canWriteDirectly {
            ring.write(input)
            return
        }

        for channel in 0..<channels {
            let destination = scratch.advanced(by: channel * scratchFrames)
            if planar {
                guard channel < bufferCount, let data = list[channel].mData else {
                    drop(frames: frames)
                    return
                }
                convert(
                    source: data.assumingMemoryBound(to: UInt8.self),
                    into: destination,
                    frames: frames,
                    stride: bytes
                )
            } else {
                guard let data = list[0].mData else {
                    drop(frames: frames)
                    return
                }
                convertInterleaved(
                    source: data.assumingMemoryBound(to: UInt8.self),
                    into: destination,
                    frames: frames,
                    channel: channel
                )
            }
        }

        // Build a planar Float32 AudioBufferList entirely on the stack; the ring
        // copies it into its own slots before ``write`` returns.
        let byteCount = MemoryLayout<AudioBufferList>.size
            + (channels - 1) * MemoryLayout<AudioBuffer>.size
        withUnsafeTemporaryAllocation(
            byteCount: byteCount, alignment: MemoryLayout<AudioBufferList>.alignment
        ) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            let header = raw.baseAddress!.bindMemory(to: AudioBufferList.self, capacity: 1)
            header.pointee.mNumberBuffers = UInt32(channels)
            let buffers = UnsafeMutableAudioBufferListPointer(header)
            for channel in 0..<channels {
                buffers[channel] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(scratch.advanced(by: channel * scratchFrames))
                )
            }
            ring.write(UnsafePointer(header))
        }
    }

    private func drop(frames: Int = 0) {
        droppedBlocks += 1
        droppedFrames += frames
    }

    private func convert(
        source: UnsafePointer<UInt8>,
        into destination: UnsafeMutablePointer<Float>,
        frames: Int,
        stride: Int
    ) {
        for frame in 0..<frames {
            destination[frame] = sample(at: source + frame * stride)
        }
    }

    private func convertInterleaved(
        source: UnsafePointer<UInt8>,
        into destination: UnsafeMutablePointer<Float>,
        frames: Int,
        channel: Int
    ) {
        let bytesPerFrame = (bits / 8) * channels
        for frame in 0..<frames {
            destination[frame] = sample(at: source + frame * bytesPerFrame + channel * (bits / 8))
        }
    }

    private func sample(at pointer: UnsafePointer<UInt8>) -> Float {
        switch (isFloat, bits) {
        case (true, 32):
            return pointer.withMemoryRebound(to: Float.self, capacity: 1) { $0.pointee }
        case (false, 16):
            let raw = pointer.withMemoryRebound(to: Int16.self, capacity: 1) { $0.pointee }
            return Float(raw) / 32_768.0
        case (false, 24):
            // Core Audio packs 24-bit signed integer little endian in three bytes.
            let value = Int32(pointer[0]) | (Int32(pointer[1]) << 8) | (Int32(pointer[2]) << 16)
            let signed = value & 0x80_0000 != 0 ? value | Int32(bitPattern: 0xFF00_0000) : value
            return Float(signed) / 8_388_608.0
        case (false, 32):
            let raw = pointer.withMemoryRebound(to: Int32.self, capacity: 1) { $0.pointee }
            return Float(raw) / 2_147_483_648.0
        default:
            return 0
        }
    }
}

/// A flag the IO thread reads or sets without a lock, on macOS 14.
final class AtomicFlag: @unchecked Sendable {
    private let storage = UnsafeMutablePointer<Int32>.allocate(capacity: 1)

    init() { storage.initialize(to: 0) }

    deinit { storage.deallocate() }

    var isSet: Bool { OSAtomicAdd32Barrier(0, storage) != 0 }

    func set() { _ = OSAtomicCompareAndSwap32Barrier(0, 1, storage) }
}
