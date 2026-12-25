import Foundation

/// Snapshot for the diagnostics window, gathered on the main thread from atomics.
struct EngineDiagnostics {
    enum PathMode: String { case none, master, direct, ring, internalReturn }
    struct Path: Identifiable {
        var name: String
        var mode = PathMode.none
        var fill: Float = 0
        var underruns: UInt64 = 0
        var overflows: UInt64 = 0
        var correctionPPM: Double = 0
        var latency = 0 // Plugin/PDC samples at the path output.
        /// Estimated delay outside the mixer, in engine frames; nil without a device.
        var outside: PathLatency?
        var id: String { name }
    }
    /// Delay between a device and the mixer, in engine frames.
    struct PathLatency: Equatable {
        /// What the device reports plus its IO buffer.
        var device = 0.0
        /// Hand-over between two independent clocks. Zero for a device that is also A1.
        var link = 0.0
        /// Underruns have made the hand-over longer than the mode asks for.
        var raised = false
        var total: Double { device + link }
    }
    struct Plugin: Identifiable {
        var id: UUID
        var target: String
        var name: String
        var latency: Int
        var lateBlocks: UInt64
        var renderMicros: Double
        var resting: Bool
        var restarts: Int
        var status: String
    }
    var running = false
    var usingFallbackClock = false
    var sampleRate = 48000.0
    var bufferFrames = 256
    var cycles: UInt64 = 0
    var cycleMicros = 0.0
    var cycleMaxMicros = 0.0
    var cycleOverruns: UInt64 = 0
    var masterLatency = 0
    var inputs: [Path] = []
    var outputs: [Path] = []
    var plugins: [Plugin] = []
    var recordingDroppedFrames: UInt64 = 0
    var playbackUnderruns: UInt64 = 0
    var blockMicros: Double { Double(bufferFrames) / max(1, sampleRate) * 1_000_000 }
    var load: Double { cycleMicros / max(1, blockMicros) }
}
