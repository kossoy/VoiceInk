import Accelerate
import Foundation

/// Removes the call's own sound from the meeting microphone, using the captured system audio as
/// the reference. Playback is never touched, unlike Apple voice processing, which ducks the call.
///
/// The plain microphone hears the loudspeakers, so other people's speech was transcribed a second
/// time as "Me"; and since room noise kept the chunker's energy gate open, the microphone was cut
/// into blind 12 s blocks that mixed that echo with the user's short replies.
///
/// Every second, over a 2 s window:
/// 1. the playback-to-microphone delay is measured (GCC-PHAT), whatever the output device;
/// 2. the echo path is fitted by least squares and the predicted echo is subtracted. A fresh fit
///    per window needs no convergence time, survives small clock jumps, and barely reacts to the
///    user talking at the same time, because their speech does not correlate with the reference;
/// 3. only stretches where something other than the echo and the room noise is heard are passed on;
///    the rest becomes digital silence, which lets the chunker cut at real pauses.
///
/// Without a reference, or with headphones, nothing is subtracted. One owner, no locking.
public struct MeetingEchoCanceller {
    public struct Block: Equatable, Sendable {
        public let start: TimeInterval
        public let samples: [Int16]
    }

    static let sampleRate = MeetingAudioChunker.sampleRate
    static let window = 32_000
    static let hop = 16_000
    static let taps = 2_000
    /// The filter starts this long before the measured delay, for early arrivals and timestamp jitter.
    static let lead = 240
    static let minimumLag = -1_600
    static let maximumLag = 24_000
    static let delaySpan = 96_000
    static let frame = 320
    /// How long to wait for late system buffers before treating them as silence.
    static let referencePatience = 16_000

    /// Residual power above this share of the predicted echo power is the user, not leftover echo.
    static let residualToEcho: Float = 0.25
    /// Local speech must exceed the room noise by this factor (RMS); clamped below.
    static let noiseFactor: Float = 2
    static let minimumGate: Float = 180
    static let maximumGate: Float = 700
    /// Frames: half width of the energy smoothing, context kept before and after local speech.
    static let smoothing = 5
    static let before = 12
    static let after = 20
    /// Consecutive smoothed frames needed: 0.1 s keeps "yes" and drops clicks.
    static let minimumRun = 5
    /// A run counts as speech with this many frames at this periodicity; keys and paper have no pitch.
    static let voicedFrames = 3
    static let voicedLevel: Float = 0.7

    private struct Track {
        var start = 0
        var samples: [Float] = []
        var end: Int { start + samples.count }

        /// Samples of `[from, to)`; what was never received reads as silence.
        func slice(_ from: Int, _ to: Int) -> [Float] {
            var out = [Float](repeating: 0, count: max(0, to - from))
            let low = max(from, start), high = min(to, end)
            if high > low { out.replaceSubrange((low - from)..<(high - from), with: samples[(low - start)..<(high - start)]) }
            return out
        }

        mutating func trim(before index: Int) {
            let count = min(samples.count, index - start)
            guard count > 0 else { return }
            samples.removeFirst(count)
            start += count
        }
    }

    private struct Frame {
        var residual: Float
        var echo: Float
        var floor: Float
        var voicing: Float
    }

    private var microphone: Track?
    private var reference = Track()
    /// Start of the next window; output before it has been cleaned.
    private var cursor = 0
    /// Second half of the previous window's result, cross-faded with the next one.
    private var tailClean: [Float] = []
    private var tailEcho: [Float] = []
    private var lag: Int?

    /// Cleaned audio that waits for the gate's look-ahead.
    private var gateStart = 0
    private var gateSamples: [Float] = []
    private var gateFrames: [Frame] = []
    /// Leading frames of `gateFrames` already emitted, kept as context.
    private var emitted = 0
    private var secondFloors: [Float] = []
    private var floorFrames: [Float] = []

    public init() {}

    /// The measured playback-to-microphone delay, once speech from the call was heard by the microphone.
    public var delay: TimeInterval? { lag.map { Double($0) / Double(Self.sampleRate) } }

    /// System audio as it is captured, on the same clock as the microphone.
    public mutating func appendReference(_ samples: [Int16], at time: TimeInterval) {
        guard !samples.isEmpty, time.isFinite else { return }
        let index = Int((time * Double(Self.sampleRate)).rounded())
        let floats = vDSP.integerToFloatingPoint(samples, floatingPointType: Float.self)
        if reference.samples.isEmpty {
            reference = Track(start: index, samples: floats)
        } else if index > reference.end + 1_600 {
            // A gap in the stream is silence. After a long one the old audio is of no use any more.
            let gap = index - reference.end
            if gap > Self.sampleRate * 60 {
                reference = Track(start: index, samples: floats)
            } else {
                reference.samples += [Float](repeating: 0, count: gap) + floats
            }
        } else if index >= reference.end - 1_600 {
            reference.samples += floats  // timestamp jitter
        } else {
            reference = Track(start: index, samples: floats)
        }
    }

    /// Raw microphone audio in, cleaned audio out, about three seconds later.
    public mutating func append(_ samples: [Int16], at time: TimeInterval) -> [Block] {
        guard !samples.isEmpty, time.isFinite else { return [] }
        let index = Int((time * Double(Self.sampleRate)).rounded())
        var blocks: [Block] = []
        if let end = microphone?.end, abs(index - end) > 1_600 { blocks = flush() }
        if microphone == nil {
            microphone = Track(start: index)
            cursor = index
            gateStart = index
        }
        microphone!.samples += vDSP.integerToFloatingPoint(samples, floatingPointType: Float.self)
        while let mic = microphone, mic.end >= cursor + Self.window {
            let needed = cursor + Self.window - (lag ?? 0)
            guard reference.end >= needed || mic.end >= cursor + Self.window + Self.referencePatience else { break }
            step(end: cursor + Self.window, final: false)
        }
        if let block = gate(final: false) { blocks.append(block) }
        return blocks
    }

    /// Everything still buffered, at a pause, a stop or a break in the microphone stream.
    public mutating func flush() -> [Block] {
        guard let mic = microphone else { return [] }
        while cursor + Self.window <= mic.end { step(end: cursor + Self.window, final: false) }
        if cursor < mic.end { step(end: mic.end, final: true) }
        let block = gate(final: true)
        microphone = nil
        tailClean = []
        tailEcho = []
        gateSamples = []
        gateFrames = []
        emitted = 0
        return block.map { [$0] } ?? []
    }

    /// Where the gate let speech through, for audio that is only analysed and not transcribed again.
    public static func speech(in blocks: [Block]) -> [MeetingTimeRange] {
        var ranges: [MeetingTimeRange] = []
        for block in blocks {
            for low in stride(from: 0, to: block.samples.count, by: frame) {
                let high = min(low + frame, block.samples.count)
                guard block.samples[low..<high].contains(where: { $0 != 0 }) else { continue }
                let start = block.start + Double(low) / Double(sampleRate)
                let end = block.start + Double(high) / Double(sampleRate)
                let joined = ranges.last.flatMap { start - $0.end < 0.001 ? $0.start : nil }
                guard let range = try? MeetingTimeRange(start: max(0, joined ?? start), end: max(0, end)) else { continue }
                if joined != nil { ranges[ranges.count - 1] = range } else { ranges.append(range) }
            }
        }
        return ranges
    }

    // MARK: - Cancellation

    /// Cleans the window that ends at `end` and hands over its finished part.
    private mutating func step(end: Int, final: Bool) {
        guard let mic = microphone else { return }
        measureDelay(end: end)
        // The last window may hold little new audio; fit it over a full window of history.
        let from = final ? max(mic.start, min(cursor, end - Self.window)) : cursor
        let signal = mic.slice(from, end)
        let echo = predictedEcho(in: signal, from: from)
        let offset = cursor - from
        var clean = Array(vDSP.subtract(signal, echo)[offset...])
        var heard = Array(echo[offset...])
        let fade = min(tailClean.count, clean.count)
        if fade > 0 {
            for i in 0..<fade {
                let weight = Float(i) / Float(fade)
                clean[i] = clean[i] * weight + tailClean[i] * (1 - weight)
                heard[i] = heard[i] * weight + tailEcho[i] * (1 - weight)
            }
        }
        let ready = final ? clean.count : Self.hop
        collect(clean: Array(clean[..<ready]), echo: Array(heard[..<ready]))
        tailClean = Array(clean[ready...])
        tailEcho = Array(heard[ready...])
        cursor += ready
        microphone!.trim(before: cursor - Self.delaySpan)
        reference.trim(before: cursor - Self.delaySpan - Self.maximumLag - Self.taps)
    }

    private mutating func measureDelay(end: Int) {
        guard let mic = microphone else { return }
        let from = max(mic.start, end - Self.delaySpan)
        guard end - from >= Self.sampleRate else { return }
        let y = mic.slice(from, end)
        let x = reference.slice(from - Self.maximumLag, end - Self.minimumLag)
        guard vDSP.rootMeanSquare(x) > 60 else { return }
        if let found = MeetingEchoMath.delay(of: y, in: x, lags: Self.maximumLag - Self.minimumLag) {
            // `x` starts maximumLag early, so a shift of s means a delay of maximumLag - s.
            lag = Self.maximumLag - found
        }
    }

    private func predictedEcho(in signal: [Float], from: Int) -> [Float] {
        let silence = [Float](repeating: 0, count: signal.count)
        guard let lag, signal.count > Self.taps * 2 else { return silence }
        let first = from - lag + Self.lead
        let x = reference.slice(first, first + signal.count)
        guard vDSP.rootMeanSquare(x) > 20 else { return silence }
        return MeetingEchoMath.fit(signal, reference: x, taps: Self.taps)
    }

    // MARK: - Gate

    private mutating func collect(clean: [Float], echo: [Float]) {
        gateSamples += clean
        // A short last frame is measured over what it has.
        for low in stride(from: 0, to: clean.count, by: Self.frame) {
            let range = low..<min(low + Self.frame, clean.count)
            let residual = vDSP.meanSquare(clean[range])
            floorFrames.append(residual.squareRoot())
            if floorFrames.count == 50 {
                secondFloors.append(floorFrames.sorted()[10])
                floorFrames.removeAll(keepingCapacity: true)
                if secondFloors.count > 30 { secondFloors.removeFirst() }
            }
            // Two frames and the longest pitch period; the end of a block looks back instead.
            let from = max(0, min(low, clean.count - Self.frame * 2 - 240))
            gateFrames.append(Frame(
                residual: residual, echo: vDSP.meanSquare(echo[range]), floor: 0,
                voicing: MeetingEchoMath.voicing(clean[from..<min(from + Self.frame * 2 + 240, clean.count)])))
        }
        let gate = min(Self.maximumGate, max(Self.minimumGate, (secondFloors.min() ?? 0) * Self.noiseFactor))
        for i in gateFrames.indices where gateFrames[i].floor == 0 { gateFrames[i].floor = gate * gate }
    }

    /// Emits frames whose look-ahead is complete, silencing those without local speech.
    private mutating func gate(final: Bool) -> Block? {
        let lookAhead = Self.before + Self.smoothing + Self.minimumRun
        let limit = final ? gateFrames.count : gateFrames.count - lookAhead
        guard limit > emitted else { return nil }
        let count = gateFrames.count
        var heard = [Bool](repeating: false, count: count)
        for i in 0..<count {
            var residual: Float = 0, echo: Float = 0
            let range = max(0, i - Self.smoothing)...min(count - 1, i + Self.smoothing)
            for j in range { residual += gateFrames[j].residual; echo += gateFrames[j].echo }
            heard[i] = residual > gateFrames[i].floor * Float(range.count) && residual > echo * Self.residualToEcho
        }
        var keep = [Bool](repeating: false, count: count)
        var i = 0
        while i < count {
            guard heard[i] else { i += 1; continue }
            var j = i
            while j < count, heard[j] { j += 1 }
            // Over a silent call only noise can open the gate, so ask for a voice there. A voice heard
            // through the call is too damaged for that test, and must not be lost.
            let voiced = (i..<j).reduce(0) { $0 + (gateFrames[$1].voicing > Self.voicedLevel ? 1 : 0) }
            let overCall = (i..<j).contains { gateFrames[$0].echo > gateFrames[$0].floor }
            // A run that reaches the end of the buffer is not finished: judge it by length only.
            if j - i >= Self.minimumRun, voiced >= Self.voicedFrames || overCall || (j == count && !final) {
                for k in max(0, i - Self.before)..<min(count, j + Self.after) { keep[k] = true }
            }
            i = j
        }
        let base = emitted * Self.frame
        let upper = min(gateSamples.count, limit * Self.frame)
        var output = [Int16](repeating: 0, count: upper - base)
        for k in emitted..<limit where keep[k] {
            for n in (k * Self.frame)..<min(upper, (k + 1) * Self.frame) {
                output[n - base] = Int16(max(-32_768, min(32_767, gateSamples[n].rounded())))
            }
        }
        let block = Block(start: Double(gateStart + base) / Double(Self.sampleRate), samples: output)
        // Keep enough emitted frames for smoothing, a run and the hang-over that reach into the next call.
        let context = Self.after + Self.minimumRun + Self.smoothing * 2
        let drop = max(0, limit - context)
        gateFrames.removeFirst(drop)
        gateSamples.removeFirst(min(gateSamples.count, drop * Self.frame))
        gateStart += drop * Self.frame
        emitted = limit - drop
        return block
    }
}

/// The signal processing behind `MeetingEchoCanceller`, free of streaming state.
enum MeetingEchoMath {
    /// Offset of `y` inside `x` in `0..<lags` by phase correlation, or nil without a clear peak.
    static func delay(of y: [Float], in x: [Float], lags: Int) -> Int? {
        let transform = Transform(length: x.count + y.count)
        let a = transform.forward(x), b = transform.forward(y)
        var cross = Spectrum(count: transform.count)
        // 200 Hz - 6 kHz: below is rumble, above codecs leave little.
        let low = transform.count * 200 / 16_000, high = transform.count * 6_000 / 16_000
        let band = low..<high
        let re = vDSP.add(multiplication: (a.re[band], b.re[band]), multiplication: (a.im[band], b.im[band]))
        let im = vDSP.subtract(multiplication: (a.im[band], b.re[band]), multiplication: (a.re[band], b.im[band]))
        let size = vForce.sqrt(vDSP.add(1e-9, vDSP.add(multiplication: (re, re), multiplication: (im, im))))
        cross.re.replaceSubrange(band, with: vDSP.divide(re, size))
        cross.im.replaceSubrange(band, with: vDSP.divide(im, size))
        let correlation = transform.inverse(cross, count: lags)
        let rms = vDSP.rootMeanSquare(correlation)
        let magnitudes = vDSP.absolute(correlation)
        let (index, peak) = vDSP.indexOfMaximum(magnitudes)
        // Chance alone peaks near 4.5 times the RMS over this many lags.
        guard rms > 0, peak > rms * 9 else { return nil }
        return Int(index)
    }

    /// The part of `y` that a causal FIR filter of `taps` coefficients explains from `reference`.
    static func fit(_ y: [Float], reference x: [Float], taps: Int) -> [Float] {
        let transform = Transform(length: y.count + taps)
        let a = transform.forward(x), b = transform.forward(y)
        var power = Spectrum(count: transform.count), cross = power
        power.re = vDSP.add(multiplication: (a.re, a.re), multiplication: (a.im, a.im))
        cross.re = vDSP.add(multiplication: (a.re, b.re), multiplication: (a.im, b.im))
        cross.im = vDSP.subtract(multiplication: (a.re, b.im), multiplication: (a.im, b.re))
        var auto = transform.inverse(power, count: taps)
        let right = transform.inverse(cross, count: taps)
        guard auto[0] > 0 else { return [Float](repeating: 0, count: y.count) }
        // Keeps near-silent bands of the reference from blowing up the filter.
        auto[0] = auto[0] * 1.0005 + 10 * Double(y.count)
        let filter = solveToeplitz(auto, right)
        let h = transform.forward(filter)
        var product = Spectrum(count: transform.count)
        product.re = vDSP.subtract(multiplication: (a.re, h.re), multiplication: (a.im, h.im))
        product.im = vDSP.add(multiplication: (a.re, h.im), multiplication: (a.im, h.re))
        return vDSP.doubleToFloat(transform.inverse(product, count: y.count))
    }

    /// Periodicity of a 40 ms frame (0...1) at 70-400 Hz: high for vowels, low for noise.
    static func voicing(_ x: ArraySlice<Float>) -> Float {
        // 4 kHz is enough for pitch.
        var low: [Float] = []
        low.reserveCapacity(x.count / 4)
        for i in stride(from: x.startIndex, to: x.endIndex - 3, by: 4) {
            let sum: Float = vDSP.sum(x[i..<(i + 4)])
            low.append(sum / 4)
        }
        let width = 160
        guard low.count > width + 10 else { return 0 }
        return low.withUnsafeBufferPointer { p in
            func dot(_ a: Int, _ b: Int) -> Float {
                var sum: Float = 0
                vDSP_dotpr(p.baseAddress! + a, 1, p.baseAddress! + b, 1, &sum, vDSP_Length(width))
                return sum
            }
            let energy = dot(0, 0)
            var best: Float = 0
            for lag in 10..<min(58, low.count - width) {
                best = max(best, dot(0, lag) / ((energy * dot(lag, lag)).squareRoot() + 1))
            }
            return best
        }
    }

    /// Levinson recursion for a symmetric positive definite Toeplitz matrix with first row `r`.
    static func solveToeplitz(_ r: [Double], _ b: [Double]) -> [Double] {
        let n = b.count
        var solution = [Double](repeating: 0, count: n)
        guard n > 0, r[0] > 0 else { return solution }
        let reversed = Array(r.reversed())  // reversed[n - 1 - k] == r[k]
        var predictor = [Double](repeating: 0, count: n)  // predictor[0] == 1
        var mirrored = [Double](repeating: 0, count: n)
        predictor[0] = 1
        var error = r[0]
        solution[0] = b[0] / r[0]
        // mirrored[k] = predictor[m - k]
        func mirror(_ m: Int) {
            predictor.withUnsafeBufferPointer { from in
                mirrored.withUnsafeMutableBufferPointer { to in
                    var one = 1.0
                    vDSP_vsmulD(from.baseAddress! + m, -1, &one, to.baseAddress!, 1, vDSP_Length(m + 1))
                }
            }
        }
        for m in 1..<n {
            // Sums over k in 0..<m of r[m - k] * v[k].
            func correlate(_ v: [Double]) -> Double {
                reversed.withUnsafeBufferPointer { left in
                    v.withUnsafeBufferPointer { right in
                        var sum = 0.0
                        vDSP_dotprD(left.baseAddress! + (n - 1 - m), 1, right.baseAddress!, 1, &sum, vDSP_Length(m))
                        return sum
                    }
                }
            }
            var reflection = -correlate(predictor) / error
            mirror(m)
            vDSP_vsmaD(mirrored, 1, &reflection, predictor, 1, &predictor, 1, vDSP_Length(m + 1))
            error *= 1 - reflection * reflection
            guard error > r[0] * 1e-12 else { break }
            var step = (b[m] - correlate(solution)) / error
            mirror(m)
            vDSP_vsmaD(mirrored, 1, &step, solution, 1, &solution, 1, vDSP_Length(m + 1))
        }
        return solution
    }

    struct Spectrum {
        var re: [Double]
        var im: [Double]
        init(count: Int) {
            re = [Double](repeating: 0, count: count)
            im = re
        }
    }

    /// Complex double FFT of the next power of two.
    final class Transform {
        let count: Int
        private let log2n: vDSP_Length
        private let setup: FFTSetupD

        init(length: Int) {
            var bits = 1
            while 1 << bits < length { bits += 1 }
            count = 1 << bits
            log2n = vDSP_Length(bits)
            setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2))!
        }

        deinit { vDSP_destroy_fftsetupD(setup) }

        func forward(_ x: [Float]) -> Spectrum { forward(vDSP.floatToDouble(x)) }

        func forward(_ x: [Double]) -> Spectrum {
            var s = Spectrum(count: count)
            s.re.replaceSubrange(0..<min(x.count, count), with: x.prefix(count))
            run(&s, FFTDirection(kFFTDirection_Forward))
            return s
        }

        /// Real part of the first `wanted` values; a half spectrum is fine up to a factor.
        func inverse(_ spectrum: Spectrum, count wanted: Int) -> [Double] {
            var s = spectrum
            run(&s, FFTDirection(kFFTDirection_Inverse))
            return vDSP.divide(s.re.prefix(wanted), Double(count))
        }

        private func run(_ s: inout Spectrum, _ direction: FFTDirection) {
            s.re.withUnsafeMutableBufferPointer { re in
                s.im.withUnsafeMutableBufferPointer { im in
                    var split = DSPDoubleSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    vDSP_fft_zipD(setup, &split, 1, log2n, direction)
                }
            }
        }
    }
}
