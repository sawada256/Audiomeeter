import Accelerate

struct MusicReading: Equatable, Sendable {
    /// nil until a steady beat has been found.
    var tempo: Double?
    /// 0 (C) ... 11 (B); nil until the harmony is clear enough.
    var key: Int?
    var isMinor = false
    /// Strength of the twelve pitch classes, the strongest at 1. All zero without tonal sound.
    var chroma = [Float](repeating: 0, count: 12)
    /// Fundamental of a single note, for tuning; nil for chords, noise and silence.
    var pitch: Double?

    static let noteNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    /// Nearest note of a frequency (A4 = 440 Hz), its octave and the deviation in cents.
    static func note(_ frequency: Double) -> (pitchClass: Int, octave: Int, cents: Double) {
        let midi = 69 + 12 * log2(frequency / 440), nearest = Int(midi.rounded())
        return (((nearest % 12) + 12) % 12, Int((Double(nearest) / 12).rounded(.down)) - 1, (midi - Double(nearest)) * 100)
    }
    /// Position on the wheel DJs mix by: neighbouring numbers and equal numbers fit together.
    static func camelot(key: Int, isMinor: Bool) -> String {
        let major = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1] // C, C♯, D ...
        return isMinor ? "\(major[(key + 3) % 12])A" : "\(major[key])B"
    }
}

/// Tempo, key and pitch of the mono sum, all from a stream decimated to about 12 kHz.
///
/// - Tempo: rises in the log spectrum form an onset curve; its autocorrelation over the last
///   12 s is read as a comb (one to four beats), with a gentle preference for 120 BPM to
///   decide between a tempo and its double.
/// - Key: spectral peaks between 65 Hz and 2.1 kHz are folded into twelve pitch classes with
///   a memory of about 30 s and compared with the 24 rotations of the Krumhansl-Kessler profiles.
/// - Pitch: normalised autocorrelation (McLeod), refined at a multiple of the period.
///
/// Not thread safe; owned by a BusAnalysisProcessor.
final class MusicAnalyzer {
    private(set) var reading = MusicReading()
    private var rate = 12000.0
    private var factor = 4
    private var filter: [Float] = []
    private var pending: [Float] = [] // Full-rate mono waiting for the decimator.
    private var history = [Float](repeating: 0, count: 8192) // Newest decimated samples at the end.
    private var untilOnset = 0, untilChroma = 0, untilPitch = 0
    private let onsetFFT = RealFFT(size: 512), chromaFFT = RealFFT(size: 8192), pitchFFT = RealFFT(size: 8192), fineFFT = RealFFT(size: 8192 * MusicAnalyzer.fine)
    private var previousSpectrum = [Float](repeating: 0, count: 256)
    private var onsets: [Float] = []
    private var sinceTempo = 0
    private var tempoVotes: [Double] = []
    private var chromaSum = [Double](repeating: 0, count: 12)
    private var tonalSeconds = 0.0
    private static let onsetHop = 128, pitchSize = 4096
    /// Steps per sample of the autocorrelation: a high note has only six samples per period.
    private static let fine = 4

    init(sampleRate: Double) { prepare(sampleRate: sampleRate) }

    /// New clock, or a gap in the audio: partial windows are dropped, results stay.
    func prepare(sampleRate: Double) {
        factor = max(1, Int((sampleRate / 12000).rounded()))
        rate = sampleRate / Double(factor)
        // Windowed sinc, -6 dB at 0.4 of the new rate. Nothing above 2.1 kHz is used for pitch.
        let taps = factor == 1 ? 1 : factor * 16 + 1, middle = Double(taps - 1) / 2, cutoff = 0.8 / Double(factor)
        filter = (0..<taps).map { tap in
            let x = Double(tap) - middle, window = taps == 1 ? 1 : 0.54 + 0.46 * cos(Double.pi * x / middle)
            return Float((x == 0 ? cutoff : sin(Double.pi * cutoff * x) / (Double.pi * x)) * window)
        }
        let sum = filter.reduce(0, +); filter = filter.map { $0 / sum }
        pending = [Float](repeating: 0, count: taps - 1)
        for index in history.indices { history[index] = 0 }
        for index in previousSpectrum.indices { previousSpectrum[index] = 0 }
        onsets = []; tempoVotes = []; sinceTempo = 0
        untilOnset = Self.onsetHop; untilChroma = 8192; untilPitch = Self.pitchSize
    }
    /// Forgets tempo and key, for the next piece.
    func reset() { reading = MusicReading(); onsets = []; tempoVotes = []; chromaSum = [Double](repeating: 0, count: 12); tonalSeconds = 0 }

    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let start = pending.count
        pending.append(contentsOf: repeatElement(0, count: frames))
        pending.withUnsafeMutableBufferPointer { buffer in
            var half: Float = 0.5
            vDSP_vasm(left, 1, right, 1, &half, buffer.baseAddress! + start, 1, vDSP_Length(frames))
        }
        let count = pending.count < filter.count ? 0 : (pending.count - filter.count) / factor + 1
        guard count > 0 else { return }
        var decimated = [Float](repeating: 0, count: count)
        vDSP_desamp(pending, vDSP_Stride(factor), filter, &decimated, vDSP_Length(count), vDSP_Length(filter.count))
        pending.removeFirst(count * factor)
        var offset = 0
        while offset < count {
            let step = min(count - offset, untilOnset, untilChroma, untilPitch)
            history.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!, keep = buffer.count - step
                memmove(base, base + step, keep * 4)
                decimated.withUnsafeBufferPointer { _ = memcpy(base + keep, $0.baseAddress! + offset, step * 4) }
            }
            offset += step; untilOnset -= step; untilChroma -= step; untilPitch -= step
            if untilOnset == 0 { untilOnset = Self.onsetHop; onset() }
            if untilPitch == 0 { untilPitch = 1024; pitch() }
            if untilChroma == 0 { untilChroma = 4096; chroma() }
        }
    }

    // MARK: Tempo

    private func onset() {
        let spectrum = onsetFFT.magnitudes(history[(history.count - 512)...])
        var rise: Float = 0
        for bin in 1..<256 {
            let level = log1pf(spectrum[bin] * 1000)
            rise += max(0, level - previousSpectrum[bin]); previousSpectrum[bin] = level
        }
        onsets.append(rise)
        let limit = Int(12 * rate) / Self.onsetHop
        if onsets.count > limit { onsets.removeFirst(onsets.count - limit) }
        sinceTempo += 1
        if sinceTempo >= Int(rate) / Self.onsetHop / 2 { sinceTempo = 0; tempo() }
    }

    private func tempo() {
        let perSecond = rate / Double(Self.onsetHop), count = onsets.count
        guard count >= Int(5 * perSecond) else { reading.tempo = nil; return }
        // Take out the slow level, so that a crescendo is not a beat.
        let reach = Int(0.4 * perSecond)
        var running = [Double](repeating: 0, count: count + 1)
        for index in 0..<count { running[index + 1] = running[index] + Double(onsets[index]) }
        var curve = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let low = max(0, index - reach), high = min(count, index + reach + 1)
            curve[index] = max(0, onsets[index] - Float((running[high] - running[low]) / Double(high - low)))
        }
        var mean: Float = 0; vDSP_meanv(curve, 1, &mean, vDSP_Length(count)); var shift = -mean
        vDSP_vsadd(curve, 1, &shift, &curve, 1, vDSP_Length(count))
        let longest = min(count * 3 / 4, Int(4 * perSecond) + 2)
        var correlation = [Double](repeating: 0, count: longest + 1)
        for lag in 0...longest {
            var sum: Float = 0
            curve.withUnsafeBufferPointer { vDSP_dotpr($0.baseAddress!, 1, $0.baseAddress! + lag, 1, &sum, vDSP_Length(count - lag)) }
            correlation[lag] = Double(sum) / Double(count - lag)
        }
        guard correlation[0] > 1e-3 else { vote(nil); return }
        func at(_ lag: Double) -> Double { let index = Int(lag); return index + 1 <= longest ? correlation[index] + (correlation[index + 1] - correlation[index]) * (lag - Double(index)) : 0 }
        // 0.25 BPM steps; one to four beats, as far as the window reaches.
        var best = (score: 0.0, bpm: 0.0, strength: 0.0)
        for step in 0...600 {
            let bpm = 50 + Double(step) * 0.25, lag = 60 / bpm * perSecond
            var sum = 0.0, used = 0.0
            for beat in 1...4 where lag * Double(beat) < Double(longest) { sum += at(lag * Double(beat)); used += 1 }
            guard used > 0 else { continue }
            let strength = sum / used / correlation[0], octaves = log2(bpm / 120)
            let score = strength * exp(-octaves * octaves / (2 * 0.9 * 0.9))
            if score > best.score { best = (score, bpm, strength) }
        }
        guard best.strength > 0.12 else { vote(nil); return }
        // The peak at the most distant beat in the window measures the period most finely.
        let lag = 60 / best.bpm * perSecond, beats = max(1, Int(Double(longest - 2) / lag))
        let centre = lag * Double(beats), width = max(1, Int(lag * 0.12))
        let range = max(1, Int(centre) - width)...min(longest - 1, Int(centre) + width)
        let top = range.max { correlation[$0] < correlation[$1] }!
        let a = correlation[top - 1], b = correlation[top], c = correlation[top + 1], bend = a - 2 * b + c
        let exact = Double(top) + (bend < 0 ? 0.5 * (a - c) / bend : 0)
        vote(60 * perSecond * Double(beats) / exact)
    }
    /// Shown once three of the last five estimates agree; a different tempo needs the same.
    private func vote(_ bpm: Double?) {
        tempoVotes.append(bpm ?? 0); if tempoVotes.count > 5 { tempoVotes.removeFirst() }
        let agreeing = tempoVotes.filter { bpm != nil && abs($0 - bpm!) < bpm! * 0.02 }
        if agreeing.count >= 3 { reading.tempo = (agreeing.reduce(0, +) / Double(agreeing.count) * 10).rounded() / 10 }
        else if tempoVotes.count == 5 && tempoVotes.allSatisfy({ $0 == 0 }) { reading.tempo = nil }
    }

    // MARK: Key

    private static let major = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minor = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    private func chroma() {
        let magnitudes = chromaFFT.magnitudes(history[...]), width = rate / 8192
        var loudest: Float = 0; vDSP_maxv(magnitudes, 1, &loudest, vDSP_Length(magnitudes.count))
        let seconds = 4096 / rate
        guard loudest > 1e-4 else { return } // Below about -80 dBFS.
        var frame = [Double](repeating: 0, count: 12)
        for bin in Int(65 / width)..<min(magnitudes.count - 1, Int(2100 / width)) {
            let value = magnitudes[bin]
            guard value > loudest * 0.02, value > magnitudes[bin - 1], value >= magnitudes[bin + 1] else { continue }
            let a = Double(log(magnitudes[bin - 1] + 1e-12)), b = Double(log(value)), c = Double(log(magnitudes[bin + 1] + 1e-12)), bend = a - 2 * b + c
            let frequency = (Double(bin) + (bend < 0 ? 0.5 * (a - c) / bend : 0)) * width
            let note = MusicReading.note(frequency)
            // Peaks between two notes (noise, drums) say little.
            frame[note.pitchClass] += Double(value).squareRoot() * exp(-note.cents * note.cents / (2 * 25 * 25))
        }
        let total = frame.reduce(0, +)
        guard total > 0 else { return }
        let keep = exp(-seconds / 30)
        for index in 0..<12 { chromaSum[index] = chromaSum[index] * keep + frame[index] / total }
        tonalSeconds += seconds
        let peak = chromaSum.max()!
        reading.chroma = chromaSum.map { Float($0 / peak) }

        func correlation(_ profile: [Double], _ root: Int) -> Double {
            let mean = chromaSum.reduce(0, +) / 12, middle = profile.reduce(0, +) / 12
            var xy = 0.0, xx = 0.0, yy = 0.0
            for index in 0..<12 { let x = chromaSum[(index + root) % 12] - mean, y = profile[index] - middle; xy += x * y; xx += x * x; yy += y * y }
            return xx > 0 ? xy / (xx * yy).squareRoot() : 0
        }
        let ranked = (0..<24).map { (index: $0, value: correlation($0 < 12 ? Self.major : Self.minor, $0 % 12)) }.sorted { $0.value > $1.value }
        guard tonalSeconds > 4 else { return }
        // One note or an interval belongs to many keys.
        guard reading.chroma.filter({ $0 > 0.1 }).count >= 3 else { reading.key = nil; return }
        if ranked[0].value > 0.6 {
            // Related keys score close together: change only for a clear lead over the shown one.
            let current = reading.key.map { $0 + (reading.isMinor ? 12 : 0) }
            let shown = ranked.first { $0.index == current }?.value ?? -1
            if ranked[0].value > shown + 0.03 { reading.key = ranked[0].index % 12; reading.isMinor = ranked[0].index >= 12 }
        } else if ranked[0].value < 0.45 { reading.key = nil }
    }

    // MARK: Pitch

    private func pitch() {
        let size = Self.pitchSize, window = Array(history[(history.count - size)...])
        var power: Float = 0; vDSP_measqv(window, 1, &power, vDSP_Length(size))
        guard power > 1e-7 else { reading.pitch = nil; return } // -70 dBFS
        let fine = Self.fine, correlation = pitchFFT.autocorrelation(window, finer: fineFFT)
        // McLeod: twice the autocorrelation over the energy of the two overlapping parts.
        // Lags count in quarters of a sample from here on.
        let longest = size / 2 * fine, shortest = max(2, Int(rate / 2100) * fine)
        var energy = 2 * Double(correlation[0]), normal = [Double](repeating: 0, count: longest + 1)
        for lag in 0...longest {
            if lag > 0 && lag % fine == 0 { let sample = lag / fine; energy -= Double(window[sample - 1] * window[sample - 1] + window[size - sample] * window[size - sample]) }
            normal[lag] = energy > 0 ? 2 * Double(correlation[lag]) / energy : 0
        }
        // Peaks after the first zero crossing; the first one near the highest is the period.
        var lag = 1
        while lag < longest && normal[lag] > 0 { lag += 1 }
        let limit = min(longest - 1, Int(rate / 38) * fine)
        guard lag < limit else { reading.pitch = nil; return }
        let peaks = (max(lag, shortest)..<limit).filter { normal[$0] > normal[$0 - 1] && normal[$0] >= normal[$0 + 1] && normal[$0] > 0 }
        guard let highest = peaks.map({ normal[$0] }).max(), highest > 0.93, let first = peaks.first(where: { normal[$0] > highest * 0.93 }) else { reading.pitch = nil; return }
        func refined(_ index: Int) -> Double {
            let a = normal[index - 1], b = normal[index], c = normal[index + 1], bend = a - 2 * b + c
            return Double(index) + (bend < 0 ? 0.5 * (a - c) / bend : 0)
        }
        // Follow the peak out to later periods: an error of the peak position is divided by their number.
        var period = refined(first), multiple = 1
        while Double(multiple * 2) * period < Double(longest) * 0.8 {
            multiple *= 2
            let centre = Int((period * Double(multiple)).rounded()), reach = max(1, Int(period / 4))
            let top = (max(1, centre - reach)...min(longest - 1, centre + reach)).max { normal[$0] < normal[$1] }!
            guard normal[top] > 0.85 else { break }
            period = refined(top) / Double(multiple)
        }
        reading.pitch = rate * Double(fine) / period
    }
}

/// Real FFT of one fixed power-of-two size, with a Hann window for spectra.
private final class RealFFT {
    private let size: Int, order: vDSP_Length, setup: FFTSetup
    private var window: [Float], real: [Float], imaginary: [Float], work: [Float]
    init(size: Int) {
        self.size = size; order = vDSP_Length(size.trailingZeroBitCount)
        setup = vDSP_create_fftsetup(order, FFTRadix(kFFTRadix2))!
        window = [Float](repeating: 0, count: size); vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        real = [Float](repeating: 0, count: size / 2); imaginary = real; work = [Float](repeating: 0, count: size)
    }
    deinit { vDSP_destroy_fftsetup(setup) }

    private func split(_ body: (inout DSPSplitComplex) -> Void) {
        real.withUnsafeMutableBufferPointer { re in imaginary.withUnsafeMutableBufferPointer { im in
            var complex = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!); body(&complex)
        } }
    }
    private func forward() {
        let half = vDSP_Length(size / 2)
        split { complex in
            work.withUnsafeBufferPointer { $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) { vDSP_ctoz($0, 2, &complex, 1, half) } }
            vDSP_fft_zrip(setup, &complex, 1, order, FFTDirection(kFFTDirection_Forward))
        }
    }
    /// Amplitude per bin (a full-scale sine reads about 1), bins 0 ..< size / 2.
    func magnitudes(_ samples: ArraySlice<Float>) -> [Float] {
        samples.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress!, 1, window, 1, &work, 1, vDSP_Length(size)) }
        forward()
        var result = [Float](repeating: 0, count: size / 2), scale = 2 / Float(size)
        split { complex in complex.imagp[0] = 0; vDSP_zvabs(&complex, 1, &result, 1, vDSP_Length(size / 2)) }
        vDSP_vsmul(result, 1, &scale, &result, 1, vDSP_Length(size / 2))
        return result
    }
    /// Linear autocorrelation of at most size / 2 samples, interpolated to the finer grid of
    /// `finer` (its size over this one) by padding the power spectrum.
    func autocorrelation(_ samples: [Float], finer: RealFFT) -> [Float] {
        for index in 0..<size { work[index] = index < samples.count ? samples[index] : 0 }
        forward()
        // Packed: DC in the real, Nyquist in the imaginary part of the first element.
        for index in finer.real.indices { finer.real[index] = 0; finer.imaginary[index] = 0 }
        finer.real[0] = real[0] * real[0]
        for bin in 1..<(size / 2) { finer.real[bin] = real[bin] * real[bin] + imaginary[bin] * imaginary[bin] }
        return finer.inverse(scale: 1 / Float(4 * size))
    }
    /// The first half of the inverse transform of `real` and `imaginary`.
    private func inverse(scale: Float) -> [Float] {
        split { complex in
            vDSP_fft_zrip(setup, &complex, 1, order, FFTDirection(kFFTDirection_Inverse))
            work.withUnsafeMutableBufferPointer { $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) { vDSP_ztoc(&complex, 1, $0, 2, vDSP_Length(size / 2)) } }
        }
        var scale = scale, result = [Float](repeating: 0, count: size / 2)
        vDSP_vsmul(work, 1, &scale, &result, 1, vDSP_Length(size / 2))
        return result
    }
}
