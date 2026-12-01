import Foundation
import Darwin

/// Real-time safe, lock-free-style multi-channel ring buffer for interleaved Float32 audio.
/// Uses a single producer (CoreAudio IOProc) and single consumer (AVAudioSourceNode render block)
/// with memory barriers and pre-allocated storage (no heap allocations on audio threads).
public final class MultiChannelRingBuffer: @unchecked Sendable {
    public let maxChannels: Int
    public let capacityFrames: Int
    private let mask: Int
    private let buffer: UnsafeMutablePointer<Float>

    private var writeFrame: Int64 = 0
    private var readFrame: Int64 = 0
    private var hasPrimed: Bool = false

    public init(maxChannels: Int = 16, capacityFramesPowerOf2: Int = 16384) {
        self.maxChannels = maxChannels
        self.capacityFrames = capacityFramesPowerOf2
        self.mask = capacityFramesPowerOf2 - 1
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: capacityFramesPowerOf2 * maxChannels)
        self.buffer.initialize(repeating: 0, count: capacityFramesPowerOf2 * maxChannels)
    }

    deinit {
        buffer.deallocate()
    }

    public func reset() {
        writeFrame = 0
        readFrame = 0
        hasPrimed = false
        buffer.initialize(repeating: 0, count: capacityFrames * maxChannels)
    }

    /// Writes `frameCount` frames of `sourceChannels` interleaved Float32 samples.
    public func write(interleavedSamples: UnsafePointer<Float>, frameCount: Int, sourceChannels: Int) {
        let chToCopy = min(sourceChannels, maxChannels)
        var w = writeFrame
        for f in 0..<frameCount {
            let slot = (Int(w) & mask) * maxChannels
            let srcBase = f * sourceChannels
            for c in 0..<chToCopy {
                buffer[slot + c] = interleavedSamples[srcBase + c]
            }
            if chToCopy < maxChannels {
                for c in chToCopy..<maxChannels {
                    buffer[slot + c] = 0
                }
            }
            w &+= 1
        }
        OSMemoryBarrier()
        writeFrame = w
    }

    /// Advances the consumer read cursor if it fell too far behind or ahead, and reads `frameCount` frames
    /// for all `maxChannels` into a pre-allocated deinterleaved scratch array or directly by channel.
    public func prepareRead(frameCount: Int) -> Int64 {
        OSMemoryBarrier()
        let w = writeFrame
        let targetCushion = Int64(max(1024, frameCount * 2))

        if !hasPrimed {
            if w >= targetCushion {
                readFrame = w - targetCushion
                hasPrimed = true
            } else {
                return -1
            }
        }

        var r = readFrame
        let available = w - r
        if available < Int64(frameCount) {
            // Let producer build a cushion without resetting cursor aggressively
            return -1
        } else if available > Int64(capacityFrames - 1024) {
            // Overrun: catch up to target cushion
            r = w - targetCushion
            readFrame = r
        }
        return r
    }

    public func readChannel(_ channel: Int, fromStartFrame startFrame: Int64, frameCount: Int, into dest: UnsafeMutablePointer<Float>) {
        guard channel < maxChannels, startFrame >= 0 else {
            dest.initialize(repeating: 0, count: frameCount)
            return
        }
        var fIdx = startFrame
        for f in 0..<frameCount {
            let slot = (Int(fIdx) & mask) * maxChannels
            dest[f] = buffer[slot + channel]
            fIdx &+= 1
        }
    }

    public func commitRead(newStartFrame: Int64, frameCount: Int) {
        guard newStartFrame >= 0 else { return }
        OSMemoryBarrier()
        readFrame = newStartFrame &+ Int64(frameCount)
    }
}
