// Run: ./Tests/run_audio_tests.sh music
import Foundation

@main struct MusicAnalyzerTests {
    struct Generator { var state: UInt64 = 88172645463325252
        mutating func next() -> Float { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return Float(state >> 40) / Float(1 << 23) - 1 } }

    static func analyse(_ samples: [Float], rate: Double, block: Int = 1024) -> MusicReading {
        let analyzer = MusicAnalyzer(sampleRate: rate)
        samples.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < samples.count { let count = min(block, samples.count - offset); analyzer.process(left: buffer.baseAddress! + offset, right: buffer.baseAddress! + offset, frames: count); offset += count }
        }
        return analyzer.reading
    }
    /// A note with six falling harmonics, struck and dying away.
    static func add(_ frequency: Double, at start: Double, seconds: Double, level: Double, to samples: inout [Float], rate: Double) {
        let first = Int(start * rate)
        for index in 0..<Int(seconds * rate) where first + index < samples.count {
            let time = Double(index) / rate; var value = 0.0
            for harmonic in 1...6 { value += sin(2 * .pi * frequency * Double(harmonic) * time) / Double(harmonic) }
            samples[first + index] += Float(value * level * exp(-3 * time) * min(1, time / 0.004) * min(1, (seconds - time) / 0.01))
        }
    }
    static func midi(_ note: Int) -> Double { 440 * pow(2, Double(note - 69) / 12) }
    /// Drums and chords in 4/4, eight bars or more.
    static func song(bpm: Double, chords: [[Int]], seconds: Double, rate: Double, drums: Bool = true) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * rate)), noise = Generator()
        let beat = 60 / bpm
        for index in 0..<Int(seconds / beat) {
            let start = Double(index) * beat, chord = chords[(index / 4) % chords.count]
            if drums {
                for sample in 0..<Int(0.12 * rate) where Int(start * rate) + sample < samples.count { // Kick
                    let time = Double(sample) / rate
                    samples[Int(start * rate) + sample] += Float(0.5 * sin(2 * .pi * (50 * time + 3 * (1 - exp(-40 * time)))) * exp(-25 * time))
                }
                for eighth in 0..<2 { let hat = Int((start + Double(eighth) * beat / 2) * rate) // Hats
                    for sample in 0..<Int(0.03 * rate) where hat + sample < samples.count { samples[hat + sample] += noise.next() * 0.12 * Float(exp(-150 * Double(sample) / rate)) } }
                if index % 2 == 1 { for sample in 0..<Int(0.1 * rate) where Int(start * rate) + sample < samples.count { samples[Int(start * rate) + sample] += noise.next() * 0.25 * Float(exp(-35 * Double(sample) / rate)) } }
            }
            if index % 2 == 0 { for note in chord { add(midi(note), at: start, seconds: beat * 1.9, level: 0.08, to: &samples, rate: rate) } }
            add(midi(chord[0] - 12), at: start, seconds: beat * 0.9, level: 0.12, to: &samples, rate: rate)
        }
        return samples
    }

    static func main() {
        // Tuner: sines, harmonics and a missing fundamental, within a cent, at every rate.
        for rate in [44100.0, 48000, 96000, 192000] {
            for frequency in [41.2, 82.41, 110, 196, 440, 446, 987.77, 1760] {
                for kind in 0..<3 where kind < 2 || frequency < 500 {
                    let samples = (0..<Int(rate)).map { index -> Float in
                        let phase = 2 * Double.pi * frequency * Double(index) / rate
                        switch kind { case 0: return Float(0.2 * sin(phase)); case 1: return Float(0.1 * sin(phase) + 0.12 * sin(2 * phase + 1) + 0.05 * sin(3 * phase)); default: return Float(0.1 * sin(2 * phase) + 0.1 * sin(3 * phase)) }
                    }
                    let found = analyse(samples, rate: rate).pitch ?? 0, cents = found > 0 ? 1200 * log2(found / frequency) : .infinity
                    precondition(abs(cents) < 1, "tuner \(frequency) Hz at \(Int(rate)), kind \(kind): \(found) Hz, \(cents) cents")
                }
            }
        }
        var noise = Generator()
        let hiss = (0..<480000).map { _ in noise.next() * 0.3 }, silence = [Float](repeating: 0, count: 480000)
        for (name, samples) in [("noise", hiss), ("silence", silence)] {
            let reading = analyse(samples, rate: 48000)
            precondition(reading.pitch == nil && reading.tempo == nil && reading.key == nil, "\(name) has no pitch, tempo or key: \(reading)")
        }
        precondition(analyse((0..<480000).map { Float(0.2 * sin(2 * .pi * 220 * Double($0) / 48000)) }, rate: 48000).key == nil, "one note is not a key")
        precondition(MusicReading.note(440).pitchClass == 9 && MusicReading.note(440).octave == 4 && MusicReading.note(261.63).octave == 4 && MusicReading.note(246.94).octave == 3)
        precondition(abs(MusicReading.note(446).cents - 23.45) < 0.1)
        for (key, minor, name) in [(9, true, "8A"), (0, false, "8B"), (7, false, "9B"), (4, true, "9A"), (5, false, "7B"), (2, true, "7A"), (6, false, "2B"), (3, true, "2A")] {
            precondition(MusicReading.camelot(key: key, isMinor: minor) == name, "camelot \(key) \(minor)")
        }

        // Tempo and key together, transposed to every root.
        let progressions: [(minor: Bool, chords: [[Int]])] = [
            (false, [[60, 64, 67], [65, 69, 72], [67, 71, 74], [60, 64, 67]]),        // I IV V I in C
            (true, [[57, 60, 64], [62, 65, 69], [64, 68, 71], [57, 60, 64]])]         // i iv V i in A minor
        var worst = 0.0
        for (index, bpm) in [72.0, 87.5, 100, 118, 124, 128, 140, 155, 174].enumerated() {
            let form = progressions[index % 2], shift = (index * 5) % 12, rate = index % 3 == 0 ? 44100.0 : 48000
            let reading = analyse(song(bpm: bpm, chords: form.chords.map { $0.map { $0 + shift } }, seconds: 24, rate: rate), rate: rate)
            let root = ((form.minor ? 9 : 0) + shift) % 12
            precondition(reading.key == root && reading.isMinor == form.minor, "key at \(bpm) BPM: \(String(describing: reading.key)) minor \(reading.isMinor), expected \(root) \(form.minor)")
            // Half or double time is a matter of taste for a listener too; the pulse must be exact.
            guard let tempo = reading.tempo, let ratio = [0.5, 1, 2].min(by: { abs(tempo - bpm * $0) < abs(tempo - bpm * $1) }) else { preconditionFailure("no tempo at \(bpm)") }
            print("\(bpm) BPM -> \(tempo)\(ratio == 1 ? "" : " (x\(ratio))"), key \(MusicReading.noteNames[root])\(form.minor ? "m" : "")")
            worst = max(worst, abs(tempo / ratio - bpm))
            precondition(abs(tempo / ratio - bpm) < 0.5, "tempo \(tempo) for \(bpm)")
            if (90...160).contains(bpm) { precondition(ratio == 1, "wrong octave at \(bpm): \(tempo)") }
        }
        // Block sizes do not matter, and a reset forgets the piece.
        let piece = song(bpm: 120, chords: progressions[0].chords, seconds: 12, rate: 48000)
        precondition(analyse(piece, rate: 48000, block: 64) == analyse(piece, rate: 48000, block: 4096))
        let analyzer = MusicAnalyzer(sampleRate: 48000)
        piece.withUnsafeBufferPointer { analyzer.process(left: $0.baseAddress!, right: $0.baseAddress!, frames: $0.count) }
        precondition(analyzer.reading.key == 0 && analyzer.reading.tempo != nil); analyzer.reset(); precondition(analyzer.reading == MusicReading())

        let start = Date(); _ = analyse(song(bpm: 128, chords: progressions[0].chords, seconds: 24, rate: 48000), rate: 48000)
        print(String(format: "Music analysis tests passed: tuner within 1 cent, tempo within %.2f BPM, key in 9 pieces; under %.1f %% of a core", worst, Date().timeIntervalSince(start) / 24 * 100))
    }
}
