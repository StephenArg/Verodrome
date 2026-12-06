import Foundation
import VerodromeKit

/// What the sound animations draw on a given screen refresh.
///
/// Audio arrives about 47 times a second and the screen refreshes 60 or more, so the
/// values here ease towards the newest audio frame rather than jumping to it. One shared
/// instance, because during a swipe between tracks two or three covers are on screen at
/// once and they must not each take their own share of the incoming frames.
@MainActor
final class VisualizerDisplay {
    static let shared = VisualizerDisplay()

    struct TracePoint {
        /// `ProcessInfo.systemUptime` of the moment the point stands for.
        var time: TimeInterval
        /// -1...1.
        var value: Float
    }

    struct Snapshot {
        /// Loudness per frequency band, low to high, each 0...1.
        var bands: [Float]
        /// A stretch of the waveform, each -1...1.
        var waveform: [Float]
        /// Overall loudness, 0...1.
        var level: Float
        /// Loudness of the lowest bands, 0...1. Kick drums and bass lines.
        var bass: Float
        /// The last few seconds of peaks, oldest first, for the seismograph.
        var trace: [TracePoint]
        var now: TimeInterval
    }

    /// Seconds of history the seismograph shows across its width.
    nonisolated static let traceWindow: TimeInterval = 3.5

    /// Seconds for a value to cover most of the distance to where it is heading. Quick
    /// on the way up so a drum hit lands on the beat, slower on the way down so bars
    /// fall rather than flicker.
    private static let bandRise: Double = 0.03
    private static let bandFall: Double = 0.2
    private static let waveEase: Double = 0.022
    private static let levelRise: Double = 0.03
    private static let levelFall: Double = 0.25
    /// With no audio for this long (paused, or between tracks) everything settles to rest.
    private static let silenceAfter: TimeInterval = 0.15
    private static let restingTraceInterval: TimeInterval = 1.0 / 30.0
    private static let bassBands = 10

    private let feed: AudioVisualizerFeed
    private var target = AudioVisualizerFrame.silent
    private var bands = AudioVisualizerFrame.silent.bands
    private var waveform = AudioVisualizerFrame.silent.waveform
    private var level: Float = 0
    private var trace: [TracePoint] = []
    private var traceUsesCrest = true
    private var lastAdvance: TimeInterval = 0
    private var lastFrameAt: TimeInterval = 0
    private var cached: Snapshot?

    init(feed: AudioVisualizerFeed = .shared) {
        self.feed = feed
    }

    /// The values for a refresh at `now`. Asking twice for the same moment costs nothing.
    func snapshot(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot {
        if let cached, now <= lastAdvance { return cached }
        // After a pause in drawing, ease as if one long refresh had passed, not minutes.
        let elapsed = lastAdvance == 0 ? 0 : min(now - lastAdvance, 0.1)
        lastAdvance = now

        let arrived = feed.drain(upTo: now)
        for timed in arrived {
            let value = traceUsesCrest ? timed.frame.crest : timed.frame.trough
            traceUsesCrest.toggle()
            trace.append(TracePoint(time: min(timed.due, now), value: value))
        }
        if let newest = arrived.last {
            target = newest.frame
            lastFrameAt = now
        } else if now - lastFrameAt > Self.silenceAfter {
            target = .silent
            // The paper keeps rolling under a pen that has stopped moving.
            if now - (trace.last?.time ?? 0) >= Self.restingTraceInterval {
                trace.append(TracePoint(time: now, value: 0))
            }
        }
        let oldest = now - Self.traceWindow - 0.25
        if let firstKept = trace.firstIndex(where: { $0.time >= oldest }), firstKept > 0 {
            trace.removeFirst(firstKept)
        }

        let rise = Self.easing(elapsed, over: Self.bandRise)
        let fall = Self.easing(elapsed, over: Self.bandFall)
        for index in bands.indices where index < target.bands.count {
            let goal = target.bands[index]
            bands[index] += (goal - bands[index]) * (goal > bands[index] ? rise : fall)
        }
        let waveStep = Self.easing(elapsed, over: Self.waveEase)
        for index in waveform.indices where index < target.waveform.count {
            waveform[index] += (target.waveform[index] - waveform[index]) * waveStep
        }
        let levelStep = Self.easing(elapsed, over: target.level > level ? Self.levelRise : Self.levelFall)
        level += (target.level - level) * levelStep

        let bassCount = min(Self.bassBands, bands.count)
        let bass = bassCount == 0 ? 0 : bands[..<bassCount].reduce(0, +) / Float(bassCount)
        let snapshot = Snapshot(bands: bands, waveform: waveform, level: level, bass: bass, trace: trace, now: now)
        cached = snapshot
        return snapshot
    }

    /// Share of the remaining distance to cover in `elapsed` seconds.
    private static func easing(_ elapsed: Double, over seconds: Double) -> Float {
        Float(1 - exp(-elapsed / seconds))
    }
}

extension VisualizerDisplay.Snapshot {
    /// A fixed, good-looking moment of music, for showing what a style looks like
    /// where nothing is playing (the settings list).
    static let sample: VisualizerDisplay.Snapshot = {
        let bandCount = AudioSpectrumAnalyzer.bandCount
        let bands = (0..<bandCount).map { index -> Float in
            let position = Float(index) / Float(bandCount - 1)
            let slope = 0.9 - 0.45 * position
            let ripple = 0.22 * sinf(position * 19) + 0.12 * sinf(position * 47 + 1)
            return max(0.08, min(1, slope + ripple))
        }
        let waveCount = AudioSpectrumAnalyzer.waveformCount
        let waveform = (0..<waveCount).map { index -> Float in
            let position = Float(index) / Float(waveCount - 1)
            return 0.6 * sinf(position * 13) + 0.3 * sinf(position * 31 + 0.7)
        }
        let window = VisualizerDisplay.traceWindow
        let pointCount = 84
        let trace = (0..<pointCount).map { index -> VisualizerDisplay.TracePoint in
            let position = Double(index) / Double(pointCount - 1)
            // Two bursts, like drum hits, on a quieter bed.
            let burst = exp(-pow((position - 0.3) * 9, 2)) + 0.8 * exp(-pow((position - 0.75) * 11, 2))
            let size = Float(0.18 + 0.75 * burst)
            return VisualizerDisplay.TracePoint(time: position * window, value: index.isMultiple(of: 2) ? size : -size)
        }
        return VisualizerDisplay.Snapshot(bands: bands, waveform: waveform, level: 0.7, bass: 0.7, trace: trace, now: window)
    }()
}
