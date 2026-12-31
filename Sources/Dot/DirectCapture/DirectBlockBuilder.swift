import AVFoundation
import Foundation

/// Assembles 100 ms Float32 blocks in the tap's layout from the ring's
/// frame-major slots. Shared by the standby direct engine and the chosen
/// direct input.
struct PCMBlock {
    let buffer: AVAudioPCMBuffer
    let frames: Int
}

/// Assembles 100 ms blocks in the tap's layout from the ring's frame-major slots.
struct DirectBlockBuilder {
    let format: AVAudioFormat
    let channels: Int
    let framesPerBlock: Int
    private var buffer: AVAudioPCMBuffer?
    private var frames = 0
    private var zeroFramesRemaining: Int

    init(format: AVAudioFormat, channels: Int, framesPerBlock: Int, zeroFrames: Int) {
        self.format = format
        self.channels = channels
        self.framesPerBlock = framesPerBlock
        self.zeroFramesRemaining = zeroFrames
    }

    mutating func append(
        _ source: UnsafePointer<Float>,
        frames count: Int,
        emit: (PCMBlock) -> Void
    ) {
        var offset = 0
        while offset < count {
            if buffer == nil {
                buffer = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(framesPerBlock)
                )
                frames = 0
            }
            guard let buffer, let data = buffer.floatChannelData else { return }
            let run = min(framesPerBlock - frames, count - offset)
            copy(
                source.advanced(by: offset * channels),
                frames: run,
                into: data,
                at: frames
            )
            frames += run
            offset += run
            if frames == framesPerBlock {
                let finished = buffer
                self.buffer = nil
                frames = 0
                emit(PCMBlock(buffer: finished, frames: framesPerBlock))
            }
        }
    }

    private mutating func copy(
        _ source: UnsafePointer<Float>,
        frames count: Int,
        into data: UnsafePointer<UnsafeMutablePointer<Float>>,
        at start: Int
    ) {
        let zeros = min(zeroFramesRemaining, count)
        zeroFramesRemaining -= zeros
        let copied = count - zeros
        if format.isInterleaved {
            let destination = data[0].advanced(by: start * channels)
            for frame in 0..<zeros {
                for channel in 0..<channels {
                    destination[frame * channels + channel] = 0
                }
            }
            if copied > 0 {
                destination.advanced(by: zeros * channels).update(
                    from: source.advanced(by: zeros * channels),
                    count: copied * channels
                )
            }
        } else {
            for channel in 0..<channels {
                let destination = data[channel].advanced(by: start)
                for frame in 0..<zeros { destination[frame] = 0 }
                for frame in 0..<copied {
                    destination[zeros + frame] = source[(zeros + frame) * channels + channel]
                }
            }
        }
    }

    mutating func takePartial() -> PCMBlock? {
        guard frames > 0, let buffer else { return nil }
        let count = frames
        self.buffer = nil
        frames = 0
        return PCMBlock(buffer: buffer, frames: count)
    }
}
