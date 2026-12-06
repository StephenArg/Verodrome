import Accelerate
import AVFoundation
import Foundation

/// Carries analysed audio from the playback engine's tap thread to whatever is drawing.
///
/// The engine hands over audio in lumps (anything from 20ms to 100ms at a time). Each
/// lump is cut into evenly spaced frames, and each frame is given the moment it should
/// be shown, so the drawing side sees steady motion instead of a burst per lump.
///
/// Times are `ProcessInfo.systemUptime` seconds on both sides.
public final class AudioVisualizerFeed: @unchecked Sendable {
    public static let shared = AudioVisualizerFeed()

    public struct TimedFrame: Sendable {
        /// When the frame should be shown.
        public var due: TimeInterval
        public var frame: AudioVisualizerFrame
    }

    /// Frames kept when nothing is reading them. Half a second's worth.
    private static let queueLimit = 32
    /// If frames are scheduled further ahead than this the clock has slipped (the
    /// engine stalled, or the app was suspended): start again from now.
    private static let maxLead: TimeInterval = 0.3

    private let lock = NSLock()
    private let analyzer = AudioSpectrumAnalyzer()
    private var queue: [TimedFrame] = []
    private var lastDue: TimeInterval = 0
    private var mono: [Float] = []

    public init() {}

    /// Takes a buffer from the engine's tap. Safe to call from any thread.
    public func ingest(_ buffer: AVAudioPCMBuffer, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return }
        let stride = buffer.stride

        lock.lock()
        defer { lock.unlock() }
        if mono.count < frames {
            mono = [Float](repeating: 0, count: frames)
        }
        mono.withUnsafeMutableBufferPointer { out in
            guard let destination = out.baseAddress else { return }
            if buffer.format.isInterleaved {
                // One block holding every channel's samples in turn.
                let source = data[0]
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += source[frame * stride + channel] }
                    destination[frame] = sum / Float(channels)
                }
            } else {
                destination.update(from: data[0], count: frames)
                for channel in 1..<channels {
                    vDSP_vadd(destination, 1, data[channel], 1, destination, 1, vDSP_Length(frames))
                }
                if channels > 1 {
                    var scale = 1 / Float(channels)
                    vDSP_vsmul(destination, 1, &scale, destination, 1, vDSP_Length(frames))
                }
            }
            analyze(UnsafeBufferPointer(start: destination, count: frames), sampleRate: buffer.format.sampleRate, now: now)
        }
    }

    /// Takes mono samples directly. For tests and for demo signals.
    public func ingest(samples: [Float], sampleRate: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        samples.withUnsafeBufferPointer { analyze($0, sampleRate: sampleRate, now: now) }
    }

    /// Hands over, oldest first, the frames whose moment has come, and forgets them.
    public func drain(upTo now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [TimedFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard let firstLater = queue.firstIndex(where: { $0.due > now }) else {
            let all = queue
            queue.removeAll(keepingCapacity: true)
            return all
        }
        guard firstLater > 0 else { return [] }
        let ready = Array(queue[..<firstLater])
        queue.removeFirst(firstLater)
        return ready
    }

    /// Drops everything waiting and forgets the audio heard so far.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        queue.removeAll(keepingCapacity: true)
        lastDue = 0
        analyzer.reset()
    }

    /// Caller holds `lock`.
    private func analyze(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, now: TimeInterval) {
        guard sampleRate > 0 else { return }
        let spacing = Double(AudioSpectrumAnalyzer.hopSize) / sampleRate
        var due = max(lastDue + spacing, now)
        if due > now + Self.maxLead { due = now }
        analyzer.append(samples, sampleRate: sampleRate) { frame in
            queue.append(TimedFrame(due: due, frame: frame))
            lastDue = due
            due += spacing
        }
        if queue.count > Self.queueLimit {
            queue.removeFirst(queue.count - Self.queueLimit)
        }
    }
}
