import Accelerate
import Foundation

/// One analysed slice of audio: everything a sound animation draws from.
public struct AudioVisualizerFrame: Sendable, Equatable {
    /// Loudness per frequency band, low to high, each 0...1.
    public var bands: [Float]
    /// A short stretch of the waveform, each -1...1.
    public var waveform: [Float]
    /// Overall loudness, 0...1.
    public var level: Float
    /// Lowest sample of the slice, -1...0.
    public var trough: Float
    /// Highest sample of the slice, 0...1.
    public var crest: Float

    public init(bands: [Float], waveform: [Float], level: Float, trough: Float, crest: Float) {
        self.bands = bands
        self.waveform = waveform
        self.level = level
        self.trough = trough
        self.crest = crest
    }

    public static let silent = AudioVisualizerFrame(
        bands: Array(repeating: 0, count: AudioSpectrumAnalyzer.bandCount),
        waveform: Array(repeating: 0, count: AudioSpectrumAnalyzer.waveformCount),
        level: 0,
        trough: 0,
        crest: 0
    )
}

/// Turns a stream of mono samples into `AudioVisualizerFrame`s, one per `hopSize` samples.
///
/// Everything is levelled against the loudest recent moment rather than against full
/// scale, so a quiet track, or one turned down by ReplayGain, still fills the display.
///
/// Not thread-safe: `AudioVisualizerFeed` calls it under a lock.
public final class AudioSpectrumAnalyzer {
    public static let bandCount = 48
    public static let waveformCount = 96
    /// Samples behind each spectrum. Long enough to tell bass notes apart.
    public static let fftSize = 2048
    /// Samples between frames: about 21ms at 48kHz.
    public static let hopSize = 1024

    private static let lowestFrequency: Float = 40
    private static let highestFrequency: Float = 16_000
    /// Music carries far less energy up high than down low. Without this the top half
    /// of the display would barely move.
    private static let tiltDbPerOctave: Float = 4
    private static let tiltRange: ClosedRange<Float> = -12...14
    /// How far below the loudest recent band a band can sit before it reads as nothing.
    private static let spectrumRangeDb: Float = 38
    private static let levelRangeDb: Float = 24
    /// How fast the "loudest recent" marks sink once the music gets quieter.
    private static let ceilingFallDbPerSecond: Float = 5
    /// The marks stop sinking here, so the noise floor of a silent passage isn't
    /// stretched to fill the display.
    private static let spectrumCeilingFloorDb: Float = -55
    private static let levelCeilingFloorDb: Float = -45
    private static let waveCeilingFloor: Float = 0.02
    private static let waveCeilingHalfLife: Float = 1.5
    /// The drawn wave is sized against a much more recent peak, so it keeps its shape
    /// through the quiet stretch between two drum hits instead of shrinking to a
    /// ripple. It is still not stretched by more than `shapeMaxBoost`, so a passage
    /// that really is quiet looks it.
    private static let shapeCeilingHalfLife: Float = 0.2
    private static let shapeMaxBoost: Float = 3.5
    /// Samples spanned by the waveform: 16ms at 48kHz, one full cycle of a 62Hz note.
    private static let waveformSpan = 768

    private let fft: vDSP.FFT<DSPSplitComplex>
    private let window: [Float]
    /// The last `fftSize` samples, oldest first.
    private var recent: [Float]
    /// New samples since the last frame.
    private var pending = 0
    private var windowed: [Float]
    private var inReal: [Float]
    private var inImag: [Float]
    private var outReal: [Float]
    private var outImag: [Float]
    private var power: [Float]

    private var bandLayoutSampleRate: Double = 0
    private var bandLayout: [Band] = []

    /// Loudest recent band in dB, where a full-scale sine is 0. Readable for tests.
    private(set) var spectrumCeilingDb: Float = AudioSpectrumAnalyzer.spectrumCeilingFloorDb
    private var levelCeilingDb: Float = AudioSpectrumAnalyzer.levelCeilingFloorDb
    private var waveCeiling: Float = AudioSpectrumAnalyzer.waveCeilingFloor
    private var shapeCeiling: Float = AudioSpectrumAnalyzer.waveCeilingFloor

    private struct Band {
        /// Bins to take the loudest of, when the band is at least a bin wide.
        var bins: ClosedRange<Int>?
        /// Position between two bins to read, when it is narrower.
        var center: Float
        var tiltDb: Float
    }

    public init() {
        let n = Self.fftSize
        let log2n = vDSP_Length(n.trailingZeroBitCount)
        // Force-unwrap: only fails for sizes vDSP can't do, and 2048 is a constant.
        fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self)!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        recent = Array(repeating: 0, count: n)
        windowed = Array(repeating: 0, count: n)
        inReal = Array(repeating: 0, count: n / 2)
        inImag = Array(repeating: 0, count: n / 2)
        outReal = Array(repeating: 0, count: n / 2)
        outImag = Array(repeating: 0, count: n / 2)
        power = Array(repeating: 0, count: n / 2)
    }

    /// Forgets the audio heard so far, as for a new track after silence.
    public func reset() {
        for index in recent.indices { recent[index] = 0 }
        pending = 0
        spectrumCeilingDb = Self.spectrumCeilingFloorDb
        levelCeilingDb = Self.levelCeilingFloorDb
        waveCeiling = Self.waveCeilingFloor
        shapeCeiling = Self.waveCeilingFloor
    }

    /// Takes in `samples` and calls `emit` once for every `hopSize` of them, so any
    /// buffer size the audio engine hands over gives evenly spaced frames.
    public func append(
        _ samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        emit: (AudioVisualizerFrame) -> Void
    ) {
        guard sampleRate > 0, let base = samples.baseAddress else { return }
        let n = Self.fftSize
        var offset = 0
        while offset < samples.count {
            let take = min(Self.hopSize - pending, samples.count - offset)
            recent.withUnsafeMutableBufferPointer { buffer in
                guard let start = buffer.baseAddress else { return }
                // Slide the old samples down and put the new ones at the end.
                start.update(from: start + take, count: n - take)
                (start + (n - take)).update(from: base + offset, count: take)
            }
            pending += take
            offset += take
            if pending >= Self.hopSize {
                pending = 0
                emit(makeFrame(sampleRate: sampleRate))
            }
        }
    }

    /// Convenience for tests and the settings previews.
    public func append(_ samples: [Float], sampleRate: Double) -> [AudioVisualizerFrame] {
        var frames: [AudioVisualizerFrame] = []
        samples.withUnsafeBufferPointer { buffer in
            append(buffer, sampleRate: sampleRate) { frames.append($0) }
        }
        return frames
    }

    // MARK: - One frame

    private func makeFrame(sampleRate: Double) -> AudioVisualizerFrame {
        let hopSeconds = Float(Double(Self.hopSize) / sampleRate)
        let bands = spectrumBands(sampleRate: sampleRate, hopSeconds: hopSeconds)

        let n = Self.fftSize
        let hop = Self.hopSize
        return recent.withUnsafeBufferPointer { buffer -> AudioVisualizerFrame in
            let newest = UnsafeBufferPointer(rebasing: buffer[(n - hop)..<n])

            var low: Float = 0
            var high: Float = 0
            vDSP_minv(newest.baseAddress!, 1, &low, vDSP_Length(hop))
            vDSP_maxv(newest.baseAddress!, 1, &high, vDSP_Length(hop))
            let peak = max(abs(low), abs(high))
            let waveDecay = powf(0.5, hopSeconds / Self.waveCeilingHalfLife)
            waveCeiling = max(peak, waveCeiling * waveDecay, Self.waveCeilingFloor)
            let waveScale = 1 / waveCeiling
            let shapeDecay = powf(0.5, hopSeconds / Self.shapeCeilingHalfLife)
            shapeCeiling = max(peak, shapeCeiling * shapeDecay, waveCeiling / Self.shapeMaxBoost)

            var meanSquare: Float = 0
            vDSP_measqv(newest.baseAddress!, 1, &meanSquare, vDSP_Length(hop))
            let levelDb = 10 * log10f(meanSquare + 1e-12)
            levelCeilingDb = max(
                levelDb,
                levelCeilingDb - Self.ceilingFallDbPerSecond * hopSeconds,
                Self.levelCeilingFloorDb
            )
            let level = Self.unit(1 - (levelCeilingDb - levelDb) / Self.levelRangeDb)

            return AudioVisualizerFrame(
                bands: bands,
                waveform: Self.waveform(from: newest, scale: 1 / shapeCeiling),
                level: level,
                trough: max(-1, min(0, low * waveScale)),
                crest: max(0, min(1, high * waveScale))
            )
        }
    }

    private func spectrumBands(sampleRate: Double, hopSeconds: Float) -> [Float] {
        let n = Self.fftSize
        let half = n / 2
        vDSP.multiply(recent, window, result: &windowed)

        inReal.withUnsafeMutableBufferPointer { inRealPtr in
            inImag.withUnsafeMutableBufferPointer { inImagPtr in
                outReal.withUnsafeMutableBufferPointer { outRealPtr in
                    outImag.withUnsafeMutableBufferPointer { outImagPtr in
                        var input = DSPSplitComplex(realp: inRealPtr.baseAddress!, imagp: inImagPtr.baseAddress!)
                        var output = DSPSplitComplex(realp: outRealPtr.baseAddress!, imagp: outImagPtr.baseAddress!)
                        // The real transform wants even samples as "real", odd as "imaginary".
                        windowed.withUnsafeBufferPointer { samples in
                            samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { pairs in
                                vDSP_ctoz(pairs, 2, &input, 1, vDSP_Length(half))
                            }
                        }
                        fft.forward(input: input, output: &output)
                        power.withUnsafeMutableBufferPointer { powerPtr in
                            vDSP_zvmags(&output, 1, powerPtr.baseAddress!, 1, vDSP_Length(half))
                        }
                    }
                }
            }
        }

        // vDSP's real transform comes out doubled, and the Hann window halves a steady
        // tone, so a full-scale sine lands on n/2. Scaling by that puts it at 0 dB.
        let reference = Float(half) * Float(half)
        if bandLayoutSampleRate != sampleRate {
            bandLayout = Self.makeBandLayout(sampleRate: sampleRate)
            bandLayoutSampleRate = sampleRate
        }

        var decibels = [Float](repeating: -120, count: Self.bandCount)
        var loudest: Float = -120
        for (index, band) in bandLayout.enumerated() {
            let value: Float
            if let bins = band.bins {
                var best: Float = 0
                for bin in bins { best = max(best, power[bin]) }
                value = best
            } else {
                // Bin 0 is the signal's constant offset, not a pitch: never read it.
                let lower = min(max(Int(band.center), 1), half - 1)
                let upper = min(lower + 1, half - 1)
                let fraction = min(max(band.center - Float(lower), 0), 1)
                value = power[lower] * (1 - fraction) + power[upper] * fraction
            }
            let db = 10 * log10f(value / reference + 1e-12) + band.tiltDb
            decibels[index] = db
            loudest = max(loudest, db)
        }

        spectrumCeilingDb = max(
            loudest,
            spectrumCeilingDb - Self.ceilingFallDbPerSecond * hopSeconds,
            Self.spectrumCeilingFloorDb
        )
        let floorDb = spectrumCeilingDb - Self.spectrumRangeDb
        return decibels.map { Self.unit(($0 - floorDb) / Self.spectrumRangeDb) }
    }

    /// Bands spaced evenly by pitch (each a fixed ratio wider than the last), the way
    /// the ear spreads them, rather than evenly by frequency.
    private static func makeBandLayout(sampleRate: Double) -> [Band] {
        let half = fftSize / 2
        let binWidth = Float(sampleRate) / Float(fftSize)
        let top = min(highestFrequency, Float(sampleRate) * 0.45)
        let bottom = min(lowestFrequency, top / 2)
        let ratio = powf(top / bottom, 1 / Float(bandCount))
        return (0..<bandCount).map { index in
            let low = bottom * powf(ratio, Float(index))
            let high = low * ratio
            let center = (low * high).squareRoot()
            let firstBin = Int((low / binWidth).rounded(.up))
            let lastBin = Int((high / binWidth).rounded(.down))
            let tilt = tiltDbPerOctave * log2f(center / 1_000)
            let tiltDb = min(max(tilt, tiltRange.lowerBound), tiltRange.upperBound)
            if lastBin >= firstBin, firstBin >= 1, lastBin < half {
                return Band(bins: firstBin...lastBin, center: center / binWidth, tiltDb: tiltDb)
            }
            return Band(bins: nil, center: center / binWidth, tiltDb: tiltDb)
        }
    }

    /// Middle frequency of each band in Hz, low to high.
    static func bandCenterFrequencies(sampleRate: Double) -> [Float] {
        let binWidth = Float(sampleRate) / Float(fftSize)
        return makeBandLayout(sampleRate: sampleRate).map { $0.center * binWidth }
    }

    /// Thins `samples` to `waveformCount` points, starting where the wave crosses zero on
    /// its way up so one frame's drawing lines up with the next instead of jittering.
    private static func waveform(from samples: UnsafeBufferPointer<Float>, scale: Float) -> [Float] {
        let span = min(waveformSpan, samples.count)
        let searchLimit = samples.count - span
        var start = 0
        if searchLimit > 1 {
            for index in 1..<searchLimit where samples[index - 1] < 0 && samples[index] >= 0 {
                start = index
                break
            }
        }
        let step = max(1, span / waveformCount)
        var points = [Float](repeating: 0, count: waveformCount)
        for point in 0..<waveformCount {
            let from = start + point * step
            let to = min(from + step, samples.count)
            guard from < to else { break }
            var sum: Float = 0
            for index in from..<to { sum += samples[index] }
            points[point] = max(-1, min(1, sum / Float(to - from) * scale))
        }
        return points
    }

    private static func unit(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return max(0, min(1, value))
    }
}
