import XCTest

@testable import MeetingCore

/// Synthetic loudspeaker echo: a voice-like signal, a room filter, a delay and room noise.
final class MeetingEchoCancellerTests: XCTestCase {
    private let rate = 16_000

    private struct Noise {
        var state: UInt64
        mutating func next() -> Float {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Float(state % 20_001) / 10_000 - 1
        }
    }

    /// Syllables of a gliding pitch with harmonics and some breath, like speech to the canceller.
    private func voice(seconds: Double, pitch: Double, level: Float, seed: UInt64) -> [Float] {
        var noise = Noise(state: seed)
        var phase = 0.0
        var result: [Float] = []
        for i in 0..<Int(seconds * Double(rate)) {
            let t = Double(i) / Double(rate)
            let glide: Double = 1 + 0.15 * sin(4.398 * t)
            phase += 2 * Double.pi * pitch * glide / Double(rate)
            var tone = 0.0
            for harmonic in 1...12 {
                let n = Double(harmonic)
                tone += sin(n * phase + n * n) / n.squareRoot()
            }
            let syllable = Float(max(0, sin(13.823 * t + Double(seed % 7))))
            let sound: Float = Float(tone) / 2 + noise.next() * 0.5
            result.append(level * syllable * sound)
        }
        return result
    }

    private func echo(of x: [Float], delay: Double, gain: Float) -> [Float] {
        let shift = Int(delay * Double(rate))
        let taps: [(Int, Float)] = [(0, 1), (37, -0.5), (211, 0.35), (640, 0.2), (1_100, -0.12)]
        return x.indices.map { i in
            taps.reduce(Float(0)) { sum, tap in
                let j = i - shift - tap.0
                return j >= 0 ? sum + x[j] * tap.1 * gain : sum
            }
        }
    }

    private func room(_ count: Int, level: Float) -> [Float] {
        var noise = Noise(state: 99)
        return (0..<count).map { _ in noise.next() * level * 1.7 }
    }

    private func pcm(_ x: [Float]) -> [Int16] { x.map { Int16(max(-32_768, min(32_767, $0))) } }

    private func run(microphone: [Float], system: [Float], referenceDelay: Int = 0) -> [Float] {
        var canceller = MeetingEchoCanceller()
        var output = [Float](repeating: 0, count: microphone.count)
        let mic = pcm(microphone), sys = pcm(system)
        func place(_ blocks: [MeetingEchoCanceller.Block]) {
            for block in blocks {
                let start = Int((block.start * Double(rate)).rounded())
                for (i, value) in block.samples.enumerated() { output[start + i] = Float(value) }
            }
        }
        for low in stride(from: 0, to: mic.count, by: 1_600) {
            let high = min(mic.count, low + 1_600)
            // The system stream may deliver later than the microphone.
            let from = max(0, low - referenceDelay), to = max(0, high - referenceDelay)
            if to > from { canceller.appendReference(Array(sys[from..<to]), at: Double(from) / Double(rate)) }
            place(canceller.append(Array(mic[low..<high]), at: Double(low) / Double(rate)))
        }
        place(canceller.flush())
        return output
    }

    private func passed(_ output: [Float], _ start: Double, _ end: Double) -> Double {
        let slice = output[Int(start * Double(rate))..<Int(end * Double(rate))]
        return Double(slice.filter { $0 != 0 }.count) / Double(slice.count)
    }

    func testOtherPeoplesSpeechFromTheLoudspeakersIsRemoved() {
        let system = voice(seconds: 20, pitch: 130, level: 3_000, seed: 3)
        for delay in [0.012, 0.055, 0.9] {  // built-in, typical, Bluetooth or a virtual device
            let heard = zip(echo(of: system, delay: delay, gain: 1.2), room(system.count, level: 150)).map(+)
            let output = run(microphone: heard, system: system)
            XCTAssertLessThan(passed(output, 0, 20), 0.03, "delay \(delay)")
        }
    }

    func testOwnSpeechSurvivesOverTheCall() throws {
        let system = voice(seconds: 24, pitch: 130, level: 3_000, seed: 3)
        var microphone = zip(echo(of: system, delay: 0.055, gain: 1), room(system.count, level: 150)).map(+)
        let long = voice(seconds: 3, pitch: 210, level: 2_500, seed: 5)
        let short = voice(seconds: 0.4, pitch: 210, level: 2_500, seed: 6)
        for (i, value) in long.enumerated() { microphone[8 * rate + i] += value }
        for (i, value) in short.enumerated() { microphone[17 * rate + i] += value }
        let output = run(microphone: microphone, system: system)
        XCTAssertGreaterThan(passed(output, 8.1, 10.8), 0.95)
        XCTAssertGreaterThan(passed(output, 17.1, 17.3), 0.95)
        XCTAssertLessThan(passed(output, 1, 7), 0.05)
        XCTAssertLessThan(passed(output, 12, 16), 0.05)

        // The chunker now sees two utterances instead of blind 12 s blocks.
        var chunker = MeetingAudioChunker(source: .microphone)
        var chunks = try chunker.append(pcm(output), at: 0)
        if let last = try chunker.flush() { chunks.append(last) }
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].range.start, 7.6, accuracy: 0.4)
        XCTAssertEqual(chunks[1].range.start, 16.6, accuracy: 0.4)
    }

    func testHeadphonesPassOwnSpeechUnchanged() {
        let system = voice(seconds: 12, pitch: 130, level: 3_000, seed: 3)
        var microphone = room(system.count, level: 100)
        let own = voice(seconds: 4, pitch: 210, level: 1_500, seed: 5)
        for (i, value) in own.enumerated() { microphone[4 * rate + i] += value }
        let output = run(microphone: microphone, system: system)
        XCTAssertGreaterThan(passed(output, 4.1, 7.8), 0.95)
        for i in stride(from: 5 * rate, to: 6 * rate, by: 101) { XCTAssertEqual(output[i], microphone[i], accuracy: 1.5) }
        XCTAssertLessThan(passed(output, 9.5, 12), 0.05)
    }

    /// Room noise above the chunker's fixed gate used to keep a microphone chunk open for 12 s.
    func testRoomNoiseAloneIsSilence() {
        let output = run(microphone: room(10 * rate, level: 320), system: [Float](repeating: 0, count: 10 * rate))
        XCTAssertLessThan(passed(output, 0, 10), 0.01)
    }

    func testLateReferenceIsWaitedForAndMissingReferenceLosesNothing() {
        let system = voice(seconds: 12, pitch: 130, level: 3_000, seed: 3)
        let heard = zip(echo(of: system, delay: 0.055, gain: 1), room(system.count, level: 150)).map(+)
        XCTAssertLessThan(passed(run(microphone: heard, system: system, referenceDelay: 9_600), 0, 10), 0.03)

        let own = zip(voice(seconds: 8, pitch: 210, level: 2_000, seed: 5), room(8 * rate, level: 100)).map(+)
        var canceller = MeetingEchoCanceller()
        var blocks = canceller.append(pcm(own), at: 3)
        blocks += canceller.flush()
        XCTAssertEqual(blocks.reduce(0) { $0 + $1.samples.count }, own.count)
        XCTAssertEqual(blocks.first?.start ?? 0, 3, accuracy: 0.0001)
        XCTAssertGreaterThan(MeetingEchoCanceller.speech(in: blocks).reduce(0) { $0 + $1.end - $1.start }, 7)
        XCTAssertNil(canceller.delay)
    }

    func testAMicrophoneGapStartsANewStretch() {
        var canceller = MeetingEchoCanceller()
        let own = pcm(voice(seconds: 1, pitch: 210, level: 2_000, seed: 5))
        var blocks = canceller.append(own, at: 1)
        blocks += canceller.append(own, at: 10)
        blocks += canceller.flush()
        XCTAssertEqual(blocks.map(\.start), [1, 10])
        XCTAssertEqual(blocks.map(\.samples.count), [rate, rate])
        XCTAssertTrue(canceller.flush().isEmpty)
    }

    func testToeplitzSolution() {
        let r = [4.0, 1.5, -0.5, 0.25], b = [1.0, -2, 3, 0.5]
        let x = MeetingEchoMath.solveToeplitz(r, b)
        for i in 0..<4 {
            XCTAssertEqual((0..<4).reduce(0.0) { $0 + r[abs(i - $1)] * x[$1] }, b[i], accuracy: 1e-9)
        }
    }
}
