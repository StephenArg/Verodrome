import AVFoundation
import XCTest
@testable import VerodromeKit

/// The numbers the sound animations draw from: that a note lands in the right place on
/// the display, that silence is flat, that quiet music still fills it, and that the audio
/// engine's lumpy deliveries come out as evenly timed frames.
final class AudioVisualizerTests: XCTestCase {
    private let sampleRate = 48_000.0
    private var hopSeconds: Double { Double(AudioSpectrumAnalyzer.hopSize) / sampleRate }

    private func sine(_ frequency: Double, amplitude: Float = 1, seconds: Double, sampleRate: Double? = nil) -> [Float] {
        let rate = sampleRate ?? self.sampleRate
        return (0..<Int(seconds * rate)).map { index in
            amplitude * Float(sin(2 * Double.pi * frequency * Double(index) / rate))
        }
    }

    /// The band whose middle frequency is nearest `frequency`.
    private func band(for frequency: Float, sampleRate: Double? = nil) -> Int {
        let centers = AudioSpectrumAnalyzer.bandCenterFrequencies(sampleRate: sampleRate ?? self.sampleRate)
        return centers.indices.min { abs(log2f(centers[$0] / frequency)) < abs(log2f(centers[$1] / frequency)) }!
    }

    private func loudestBand(_ frame: AudioVisualizerFrame) -> Int {
        frame.bands.indices.max { frame.bands[$0] < frame.bands[$1] }!
    }

    // MARK: - Analyzer

    func testOneFrameComesOutForEveryHopOfSamples() {
        let analyzer = AudioSpectrumAnalyzer()
        // 4800 samples is what the engine hands over at 48kHz: four hops and a bit.
        XCTAssertEqual(analyzer.append(sine(440, seconds: 0.1), sampleRate: sampleRate).count, 4)
        // The bit left over is kept: 320 more samples complete the fifth hop.
        XCTAssertEqual(analyzer.append([Float](repeating: 0, count: 320), sampleRate: sampleRate).count, 1)
        XCTAssertEqual(analyzer.append([Float](repeating: 0, count: 1023), sampleRate: sampleRate).count, 0)
        XCTAssertEqual(analyzer.append([0], sampleRate: sampleRate).count, 1)
    }

    func testFramesHaveTheAdvertisedShape() throws {
        let frame = try XCTUnwrap(AudioSpectrumAnalyzer().append(sine(440, seconds: 0.1), sampleRate: sampleRate).last)
        XCTAssertEqual(frame.bands.count, AudioSpectrumAnalyzer.bandCount)
        XCTAssertEqual(frame.waveform.count, AudioSpectrumAnalyzer.waveformCount)
        XCTAssertEqual(AudioVisualizerFrame.silent.bands.count, AudioSpectrumAnalyzer.bandCount)
        XCTAssertEqual(AudioVisualizerFrame.silent.waveform.count, AudioSpectrumAnalyzer.waveformCount)
        XCTAssertTrue(frame.bands.allSatisfy { (0...1).contains($0) })
        XCTAssertTrue(frame.waveform.allSatisfy { (-1...1).contains($0) })
    }

    func testSilenceIsFlat() {
        let frames = AudioSpectrumAnalyzer().append([Float](repeating: 0, count: 48_000), sampleRate: sampleRate)
        XCTAssertFalse(frames.isEmpty)
        for frame in frames {
            XCTAssertEqual(frame, .silent)
        }
    }

    func testANoteLightsItsOwnBandAndLittleElse() throws {
        for frequency in [100.0, 440, 1_000, 5_000, 12_000] {
            let analyzer = AudioSpectrumAnalyzer()
            let frame = try XCTUnwrap(analyzer.append(sine(frequency, seconds: 0.5), sampleRate: sampleRate).last)
            let expected = band(for: Float(frequency))
            XCTAssertLessThanOrEqual(abs(loudestBand(frame) - expected), 1, "\(frequency) Hz")
            XCTAssertGreaterThan(frame.bands[expected], 0.85, "\(frequency) Hz")
            // Two octaves away the note should be gone.
            for other in [frequency / 4, frequency * 4] where other > 45 && other < 15_000 {
                XCTAssertLessThan(frame.bands[band(for: Float(other))], 0.1, "\(other) Hz while playing \(frequency) Hz")
            }
        }
    }

    func testANoteLandsInTheSameBandAtAnotherSampleRate() throws {
        let rate = 44_100.0
        let analyzer = AudioSpectrumAnalyzer()
        let frame = try XCTUnwrap(analyzer.append(sine(1_000, seconds: 0.5, sampleRate: rate), sampleRate: rate).last)
        XCTAssertLessThanOrEqual(abs(loudestBand(frame) - band(for: 1_000, sampleRate: rate)), 1)
    }

    /// The display is levelled against the loudest recent sound. That only works if the
    /// measurement underneath is right: a full-scale 1kHz tone is 0 dB.
    func testAFullScaleToneMeasuresZeroDecibels() {
        let analyzer = AudioSpectrumAnalyzer()
        _ = analyzer.append(sine(1_000, seconds: 0.5), sampleRate: sampleRate)
        XCTAssertEqual(analyzer.spectrumCeilingDb, 0, accuracy: 2)

        let quiet = AudioSpectrumAnalyzer()
        _ = quiet.append(sine(1_000, amplitude: 0.1, seconds: 0.5), sampleRate: sampleRate)
        XCTAssertEqual(quiet.spectrumCeilingDb, -20, accuracy: 2)
    }

    func testQuietMusicStillFillsTheDisplay() throws {
        let analyzer = AudioSpectrumAnalyzer()
        // 26 dB down: a track played well below full volume.
        let frame = try XCTUnwrap(analyzer.append(sine(1_000, amplitude: 0.05, seconds: 0.5), sampleRate: sampleRate).last)
        XCTAssertGreaterThan(frame.bands[band(for: 1_000)], 0.9)
        XCTAssertGreaterThan(frame.level, 0.9)
        XCTAssertGreaterThan(frame.crest, 0.9)
        XCTAssertLessThan(frame.trough, -0.9)
    }

    func testTheDisplayAdjustsWhenTheMusicGetsQuieter() throws {
        let analyzer = AudioSpectrumAnalyzer()
        let index = band(for: 1_000)
        _ = analyzer.append(sine(1_000, seconds: 1), sampleRate: sampleRate)

        // Right after the drop the quiet passage reads as quiet...
        let justAfter = try XCTUnwrap(analyzer.append(sine(1_000, amplitude: 0.1, seconds: 0.2), sampleRate: sampleRate).last)
        XCTAssertLessThan(justAfter.bands[index], 0.7)
        // ...and a few seconds on it has the display to itself again.
        let later = try XCTUnwrap(analyzer.append(sine(1_000, amplitude: 0.1, seconds: 6), sampleRate: sampleRate).last)
        XCTAssertGreaterThan(later.bands[index], 0.9)
    }

    func testNoiseTooFaintToHearIsNotBlownUp() throws {
        let analyzer = AudioSpectrumAnalyzer()
        // 100 dB down: the rounding noise of a silent stretch.
        let frame = try XCTUnwrap(analyzer.append(sine(1_000, amplitude: 0.00001, seconds: 8), sampleRate: sampleRate).last)
        XCTAssertLessThan(frame.bands.max() ?? 1, 0.05)
        XCTAssertLessThan(frame.level, 0.05)
    }

    func testTheWaveformStartsOnAnUpwardCrossing() throws {
        let analyzer = AudioSpectrumAnalyzer()
        // 187.5Hz repeats every 256 samples, so three cycles fit the waveform's span.
        let frame = try XCTUnwrap(analyzer.append(sine(187.5, seconds: 0.5), sampleRate: sampleRate).last)
        XCTAssertLessThan(abs(frame.waveform[0]), 0.35, "starts near the middle")
        XCTAssertGreaterThan(frame.waveform[4], frame.waveform[0], "and heads up")
        XCTAssertGreaterThan(frame.waveform.max() ?? 0, 0.85)
        XCTAssertLessThan(frame.waveform.min() ?? 0, -0.85)
        XCTAssertEqual(frame.crest, 1, accuracy: 0.05)
        XCTAssertEqual(frame.trough, -1, accuracy: 0.05)
    }

    /// The drawn wave follows a much more recent peak than the seismograph's trace, so
    /// it doesn't shrink to a ripple between two drum hits.
    func testTheWaveKeepsItsShapeBetweenLoudMoments() throws {
        let analyzer = AudioSpectrumAnalyzer()
        _ = analyzer.append(sine(187.5, seconds: 1), sampleRate: sampleRate)
        // Half as loud, half a second on.
        let frame = try XCTUnwrap(analyzer.append(sine(187.5, amplitude: 0.5, seconds: 0.5), sampleRate: sampleRate).last)
        XCTAssertGreaterThan(frame.waveform.max() ?? 0, 0.85, "the wave is back to full height")
        XCTAssertLessThan(frame.crest, 0.75, "while the trace still shows it as the quieter part")
    }

    func testAReallyQuietPassageStillDrawsSmall() throws {
        let analyzer = AudioSpectrumAnalyzer()
        _ = analyzer.append(sine(187.5, seconds: 1), sampleRate: sampleRate)
        // 30 dB down.
        let frame = try XCTUnwrap(analyzer.append(sine(187.5, amplitude: 0.03, seconds: 0.5), sampleRate: sampleRate).last)
        XCTAssertLessThan(frame.waveform.max() ?? 1, 0.3)
    }

    func testResetForgetsTheLoudPast() throws {
        let analyzer = AudioSpectrumAnalyzer()
        _ = analyzer.append(sine(1_000, seconds: 1), sampleRate: sampleRate)
        analyzer.reset()
        let frame = try XCTUnwrap(analyzer.append(sine(1_000, amplitude: 0.05, seconds: 0.5), sampleRate: sampleRate).last)
        XCTAssertGreaterThan(frame.bands[band(for: 1_000)], 0.9)
    }

    // MARK: - Feed

    func testALumpOfAudioIsSpreadOverTheTimeItCovers() {
        let feed = AudioVisualizerFeed()
        feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 100)

        // The first frame is due at once, the rest one hop apart.
        XCTAssertEqual(feed.drain(upTo: 100).count, 1)
        XCTAssertEqual(feed.drain(upTo: 100).count, 0, "a frame is handed over once")
        XCTAssertEqual(feed.drain(upTo: 100 + hopSeconds * 2.5).count, 2)
        let rest = feed.drain(upTo: 200)
        XCTAssertEqual(rest.count, 1)
        XCTAssertEqual(rest[0].due, 100 + hopSeconds * 3, accuracy: 0.0001)
    }

    func testTheNextLumpCarriesOnWhereTheLastLeftOff() {
        let feed = AudioVisualizerFeed()
        feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 100)
        // Arrives a little early: before the previous lump's last frame is due.
        feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 100.05)
        let dues = feed.drain(upTo: 200).map(\.due)
        XCTAssertEqual(dues.count, 9)
        for (earlier, later) in zip(dues, dues.dropFirst()) {
            XCTAssertEqual(later - earlier, hopSeconds, accuracy: 0.0001)
        }
    }

    func testALateLumpStartsFromNow() {
        let feed = AudioVisualizerFeed()
        feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 100)
        _ = feed.drain(upTo: 200)
        // After a pause: nothing is scheduled in the past.
        feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 130)
        XCTAssertEqual(feed.drain(upTo: 200).first?.due, 130)
    }

    func testFramesNobodyReadsDoNotPileUp() {
        let feed = AudioVisualizerFeed()
        for _ in 0..<50 {
            feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 100)
        }
        let waiting = feed.drain(upTo: 1_000)
        XCTAssertLessThanOrEqual(waiting.count, 32)
        // Never scheduled far into the future either, however much arrives at once.
        XCTAssertLessThan(waiting.map(\.due).max() ?? 0, 100.5)
    }

    func testResetDropsWhatIsWaiting() {
        let feed = AudioVisualizerFeed()
        feed.ingest(samples: sine(440, seconds: 0.1), sampleRate: sampleRate, now: 100)
        feed.reset()
        XCTAssertTrue(feed.drain(upTo: 200).isEmpty)
    }

    // MARK: - Engine buffers

    private func stereoBuffer(left: [Float], right: [Float], interleaved: Bool = false) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: interleaved
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)))
        buffer.frameLength = AVAudioFrameCount(left.count)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for index in left.indices {
            if interleaved {
                data[0][index * 2] = left[index]
                data[0][index * 2 + 1] = right[index]
            } else {
                data[0][index] = left[index]
                data[1][index] = right[index]
            }
        }
        return buffer
    }

    func testAStereoBufferIsMixedToOneChannel() throws {
        let tone = sine(1_000, seconds: 0.5)
        for interleaved in [false, true] {
            let feed = AudioVisualizerFeed()
            feed.ingest(try stereoBuffer(left: tone, right: tone, interleaved: interleaved), now: 100)
            let frame = try XCTUnwrap(feed.drain(upTo: 200).last?.frame, "interleaved: \(interleaved)")
            XCTAssertEqual(loudestBand(frame), band(for: 1_000), accuracy: 1, "interleaved: \(interleaved)")
            XCTAssertGreaterThan(frame.level, 0.9, "interleaved: \(interleaved)")
        }
    }

    /// Proof that both channels are read: opposite signals cancel to silence.
    func testOppositeChannelsCancel() throws {
        let tone = sine(1_000, seconds: 0.5)
        for interleaved in [false, true] {
            let feed = AudioVisualizerFeed()
            feed.ingest(try stereoBuffer(left: tone, right: tone.map { -$0 }, interleaved: interleaved), now: 100)
            let frames = feed.drain(upTo: 200)
            XCTAssertFalse(frames.isEmpty)
            XCTAssertTrue(frames.allSatisfy { $0.frame == .silent }, "interleaved: \(interleaved)")
        }
    }

    func testAnEmptyBufferIsIgnored() throws {
        let feed = AudioVisualizerFeed()
        let buffer = try stereoBuffer(left: [0], right: [0])
        buffer.frameLength = 0
        feed.ingest(buffer, now: 100)
        XCTAssertTrue(feed.drain(upTo: 200).isEmpty)
    }
}
