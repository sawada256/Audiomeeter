// Review experiment, not part of run_audio_tests.sh. Counts heap allocations and frees
// made inside the render cycle (malloc_logger hook in hook.c), in steady state and with
// settings edits between cycles. Result on 2026-12-25: 0 and 0.
//   MM=$PWD/.build/arm64-apple-macosx/debug/VMNative.build/module.modulemap
//   clang -c Tests/experiments/RenderAllocations/hook.c -o .build/exp/hook.o   (plus native.o and worker.o as in run_audio_tests.sh)
//   swiftc -O -DVM_AUDIO_TESTS hook.o worker.o native.o -Xcc -fmodule-map-file=$MM <Localization + ENGINE_TEST_SOURCES> Tests/experiments/RenderAllocations/main.swift
import Foundation
@_silgen_name("hook_install") func hook_install()
@_silgen_name("hook_arm") func hook_arm(_ on: Int32)
@_silgen_name("hook_count") func hook_count() -> Int
@_silgen_name("hook_frees") func hook_frees() -> Int
@_silgen_name("hook_clear") func hook_clear()
let e = AudiomeeterEngine()
try! e.configureClock(rate: 48000, frames: 256)
for s in StripID.allCases { e.updateStripSettings(strip: s) { $0.routing = RoutingMatrix(a1: true, b1: s.isHardware); $0.deviceUID = "dev-\(s.rawValue)" } }
e.updateBusSettings(bus: .A1) { $0.isEQEnabled = true; $0.eqConfig.isEnabled = true; $0.eqConfig.bands[2].gainDB = 4; $0.limiterLookaheadMS = 5 }
e.updateStripSettings(strip: .hardware1) { $0.padMode = .pitch; $0.padPitch = PadState(x: 0.2, y: 0) }
e.updateStripSettings(strip: .hardware2) { $0.dynamics.compKnob = 5; $0.dynamics.gateKnob = 3 }
let block = [Float](repeating: 0.1, count: 512)
hook_install()
func cycle() { for s in StripID.allCases { e.feedOffline(s, block) }; hook_arm(1); e.renderOfflineDevice(input: nil, output: nil); hook_arm(0) }
for _ in 0..<20 { cycle() }
hook_clear()
for _ in 0..<500 { cycle() }
print("steady state, 500 cycles: mallocs \(hook_count()) frees \(hook_frees())")
hook_clear()
for i in 0..<500 {
    // UI edits between cycles: fader, EQ band, routing, mute, pad; meter polls drain the retired snapshot
    e.updateStripSettings(strip: .hardware1) { $0.gainDB = Float(i % 12) - 6 }
    e.updateBusSettings(bus: .A1) { $0.eqConfig.bands[2].gainDB = Float(i % 7) }
    e.updateStripSettings(strip: .hardware3) { $0.routing[.A2] = i % 2 == 0 }
    _ = e.getStripMeter(strip: .hardware1)
    cycle()
}
print("with UI edits between cycles, 500 cycles: mallocs \(hook_count()) frees \(hook_frees())")
hook_clear(); hook_arm(1); let probe = [Int](repeating: 1, count: 1000 + Int(CommandLine.arguments.count)); hook_arm(0)
print("hook sanity (one array allocation): mallocs \(hook_count()) \(probe.count)")
