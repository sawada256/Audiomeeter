import Foundation
import Accelerate
import VMNative

/// Audio callback only copies to a bounded SPSC ring while a visible analyzer is enabled.
final class SpectrumCapture {
    let ring = StereoRingBuffer(capacityFrames: 32768)
    private let selected = vm_counter_create()!
    private let rate = vm_counter_create()!
    deinit { vm_counter_destroy(selected); vm_counter_destroy(rate) }
    func select(_ bus: BusID?) { vm_counter_store(selected, bus.map { UInt64($0.rawValue + 1) } ?? 0) }
    var sampleRate: Float { Float(vm_counter_load(rate)) }
    func write(bus: BusID, buffer: UnsafePointer<Float>, frames: Int, sampleRate: Float) {
        guard vm_counter_load(selected) == UInt64(bus.rawValue + 1) else { return }
        vm_counter_store(rate, UInt64(sampleRate))
        ring.write(from: buffer, frameCount: frames)
    }
}

enum SpectrumWindow: String, CaseIterable { case hann = "Hann", blackman = "Blackman", rectangular = "Rectangular" }

/// Runs on the analysis queue, never on the render callback.
final class SpectrumFFT {
    let size: Int
    private let setup: FFTSetup
    private let logSize: vDSP_Length
    private var window: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private let scale: Float
    init(size: Int = 8192, window type: SpectrumWindow = .hann) {
        self.size = [2048,4096,8192,16384].contains(size) ? size : 8192
        logSize = vDSP_Length(log2(Double(self.size)))
        setup = vDSP_create_fftsetup(logSize, FFTRadix(kFFTRadix2))!
        let count = self.size
        window = (0..<count).map { i in
            let phase = 2 * Float.pi * Float(i) / Float(count)
            switch type {
            case .hann: return 0.5 - 0.5 * cosf(phase)
            case .blackman: return 0.42 - 0.5 * cosf(phase) + 0.08 * cosf(2 * phase)
            case .rectangular: return 1
            }
        }
        scale = 2 / window.reduce(0,+)
        real = [Float](repeating:0,count:self.size); imaginary = real
    }
    deinit { vDSP_destroy_fftsetup(setup) }
    /// Mean power of both channels per bin. Left and right share one complex FFT as real and
    /// imaginary part: |Z[k]|^2 + |Z[size-k]|^2 is then twice the sum of their powers.
    func powers(_ stereo: [Float]) -> [Float] {
        precondition(stereo.count >= size * 2)
        let count = vDSP_Length(size), half = size / 2
        var result = [Float](repeating:0,count:half)
        stereo.withUnsafeBufferPointer { input in
            real.withUnsafeMutableBufferPointer { r in
                imaginary.withUnsafeMutableBufferPointer { im in
                    let re = r.baseAddress!, i = im.baseAddress!
                    vDSP_vmul(input.baseAddress!,2,window,1,re,1,count)
                    vDSP_vmul(input.baseAddress!+1,2,window,1,i,1,count)
                    var split = DSPSplitComplex(realp:re,imagp:i)
                    vDSP_fft_zip(setup,&split,1,logSize,FFTDirection(FFT_FORWARD))
                    vDSP_vsq(re,1,re,1,count)
                    vDSP_vma(i,1,i,1,re,1,re,1,count)
                    var gain = scale*scale*0.25
                    vDSP_vasm(re+1,1,re+size-1,-1,&gain,&result[1],1,vDSP_Length(half-1))
                    result[0] = re[0]*2*gain
                }
            }
        }
        return result
    }
    static func display(_ powers: [Float], rate: Float, size: Int, slope: Float, smoothing: Float = 1.0/6) -> [Float] {
        guard rate > 0 else { return [Float](repeating:-120,count:256) }
        return (0..<256).map { i in
            let frequency = 20 * powf(20000.0/20,Float(i)/255)
            let halfWidth = max(1.0/48,smoothing)/2
            let low = max(1,Int(frequency*powf(2,-halfWidth)*Float(size)/rate))
            let high = min(powers.count-1,max(low,Int(frequency*powf(2,halfWidth)*Float(size)/rate)))
            guard low <= high else { return -120 }
            var sum: Float = 0
            for bin in low...high { sum += powers[bin] }
            return max(-120,10*log10f(max(1e-12,sum/Float(high-low+1))) + slope*log2f(frequency/1000))
        }
    }
}

/// Single-slot display mailbox. Never touched by the real-time audio callback.
/// Slow UI consumers receive only the newest frame; obsolete sessions cannot publish.
final class SpectrumFrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var frame: [Float]?
    private var listener: (() -> Void)?
    @discardableResult func invalidate() -> Int {
        lock.lock(); defer { lock.unlock() }
        generation += 1; frame = nil; return generation
    }
    /// Called (on the publishing thread, outside the lock) after each accepted frame,
    /// so a display can take it then instead of polling the mailbox.
    func setListener(_ listener: (() -> Void)?) {
        lock.lock(); self.listener = listener; lock.unlock()
    }
    func publish(_ values: [Float], generation token: Int) {
        lock.lock()
        let accepted = token == generation
        if accepted { frame = values }
        let notify = accepted ? listener : nil
        lock.unlock()
        notify?()
    }
    func take() -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        let result = frame; frame = nil; return result
    }
}
