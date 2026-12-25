#!/bin/bash
# Builds and runs the benchmark, optimised like the app. Needs one run of Tests/run_audio_tests.sh before.
set -euo pipefail
cd "$(dirname "$0")/../../.."
E=Sources/AudioEngine; OUT=.build/audio-tests
swiftc -O -wmo -DVM_AUDIO_TESTS Sources/Localization/*.swift $OUT/worker.o -Xcc "-fmodule-map-file=$PWD/.build/arm64-apple-macosx/debug/VMNative.build/module.modulemap" $OUT/native.o \
    $E/{AudioTypes,RingBuffer,DSPProcessor,ParametricEQ,InputPadDSP,SpectrumAnalysis,BusAnalysisTap,Resampler,AudioBufferIO,AudioDeviceManager,AudioDeviceIO,AudioRecorderPlayer,PlaybackStreamer,DAWDuplexTransport,LatencyCompensation,PluginInserts,SidechainRouting,AudiomeeterEngine,EngineDiagnostics}.swift \
    Tests/experiments/EngineLoad/main.swift -o $OUT/engine-load
$OUT/engine-load "$@"
