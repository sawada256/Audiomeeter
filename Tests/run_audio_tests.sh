#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$TASK_ROOT"
mkdir -p .build/audio-tests
if [ ! -d .build/dependencies/JUCE ]; then ./build_plugin_host.sh; fi
swift build > .build/audio-tests/build.log 2>&1
swiftc Sources/Localization/*.swift Tests/LocalizationTests.swift -o .build/audio-tests/localization
.build/audio-tests/localization
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift Sources/State/DesktopControlsPreferences.swift Tests/DesktopControlsTests.swift -o .build/audio-tests/desktop-controls
.build/audio-tests/desktop-controls
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift Sources/State/DesktopControlsPreferences.swift Sources/State/MediaKeyCapture.swift Tests/MediaCaptureLifecycleTests.swift -o .build/audio-tests/media-capture
.build/audio-tests/media-capture
MODULE_MAP="$TASK_ROOT/.build/arm64-apple-macosx/debug/VMNative.build/module.modulemap"
clang -c Native/Realtime/VMNative.c -I Native/Realtime/include -o .build/audio-tests/native.o
clang -c Native/Realtime/PluginWorkerBridge.c -I Native/Realtime/include -o .build/audio-tests/worker.o
SWIFT_FLAGS=(.build/audio-tests/worker.o -Xcc "-fmodule-map-file=$MODULE_MAP" .build/audio-tests/native.o)
swiftc -O "${SWIFT_FLAGS[@]}" Sources/Localization/*.swift Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/DSPProcessor.swift Sources/AudioEngine/ParametricEQ.swift Sources/AudioEngine/InputPadDSP.swift Sources/AudioEngine/SpectrumAnalysis.swift Tests/PadSpectrumTests.swift -o .build/audio-tests/pad-spectrum
.build/audio-tests/pad-spectrum
swiftc -O "${SWIFT_FLAGS[@]}" Sources/Localization/*.swift Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/DSPProcessor.swift Sources/AudioEngine/ParametricEQ.swift Sources/AudioEngine/InputPadDSP.swift Tests/ParametricEQTests.swift -o .build/audio-tests/parametric-eq
.build/audio-tests/parametric-eq
# Add --benchmark to the second line for the CPU cost per bus.
swiftc -O "${SWIFT_FLAGS[@]}" Sources/Localization/*.swift Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/SpectrumAnalysis.swift Sources/AudioEngine/BusAnalysisTap.swift Sources/AudioEngine/VUBallistics.swift Sources/AudioEngine/ScaledMeter.swift Sources/AudioEngine/LoudnessMeter.swift Sources/AudioEngine/StereoImageAnalyzer.swift Sources/AudioEngine/BusAnalyzer.swift Tests/BusAnalysisTests.swift -o .build/audio-tests/bus-analysis
.build/audio-tests/bus-analysis
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/RingBuffer.swift Tests/PlaybackBufferTests.swift -o .build/audio-tests/playback
.build/audio-tests/playback
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -O "${SWIFT_FLAGS[@]}" Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/Resampler.swift Tests/LongRunClockDriftTests.swift -o .build/audio-tests/drift
.build/audio-tests/drift
cmake -S Native/PluginHost -B .build/plugin-host -DJUCE_SOURCE="$TASK_ROOT/.build/dependencies/JUCE" -DCMAKE_BUILD_TYPE=Release -DVM_BUILD_TEST_PLUGIN=ON > .build/audio-tests/plugin-build.log 2>&1
cmake --build .build/plugin-host --parallel 4 >> .build/audio-tests/plugin-build.log 2>&1
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/AudioBufferIO.swift Sources/AudioEngine/DSPProcessor.swift Sources/AudioEngine/ParametricEQ.swift Sources/AudioEngine/InputPadDSP.swift Sources/AudioEngine/Resampler.swift Sources/AudioEngine/AudioRecorderPlayer.swift Sources/AudioEngine/PlaybackStreamer.swift Tests/AudioRegressionTests.swift -o .build/audio-tests/regression
.build/audio-tests/regression "$TASK_ROOT/.build/audio-tests" "$TASK_ROOT/.build/plugin-host"
swiftc Sources/Localization/*.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/AudioRecorderPlayer.swift Sources/AudioEngine/PlaybackStreamer.swift Tests/RecorderLifecycleTests.swift -o .build/audio-tests/recorder-lifecycle
.build/audio-tests/recorder-lifecycle

clang -O2 -Wno-format-extra-args -framework CoreAudio -framework CoreFoundation -framework Accelerate Tests/DriverTrimTests.c -o .build/audio-tests/driver-trim
.build/audio-tests/driver-trim

# The HAL integration test is opt-in because it needs the revised installed driver.
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/AppTrimTransport.swift Tests/AppTrimHALTests.swift -o .build/audio-tests/hal-trim
if [ "${VM_TEST_INSTALLED_HAL:-0}" = 1 ]; then .build/audio-tests/hal-trim; fi

clang -O2 -Wno-format-extra-args -framework CoreAudio -framework CoreFoundation -framework Accelerate Tests/DriverDuplexTests.c -o .build/audio-tests/driver-duplex
.build/audio-tests/driver-duplex
for VM_DUPLEX in 1 0; do # AUX2 and B3
    clang -O2 -Wno-format-extra-args -DVM_DAW_DUPLEX=$VM_DUPLEX -framework CoreAudio -framework CoreFoundation -framework Accelerate Tests/DriverOnDemandTests.c -o .build/audio-tests/driver-on-demand
    .build/audio-tests/driver-on-demand
done
# Switching the real AUX2/B3 devices is opt-in: it needs the installed drivers and changes
# the Mac's device list for a few seconds.
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/AudioDeviceManager.swift Sources/AudioEngine/VirtualDevicePublisher.swift Tests/VirtualDevicePublisherTests.swift -o .build/audio-tests/virtual-device-publisher
.build/audio-tests/virtual-device-publisher
if [ "${VM_TEST_ON_DEMAND_HAL:-0}" = 1 ]; then .build/audio-tests/virtual-device-publisher --installed; fi
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/LatencyCompensation.swift Sources/AudioEngine/PluginInserts.swift Tests/PluginWorkerTests.swift -o .build/audio-tests/plugin-worker
.build/audio-tests/plugin-worker
clang -O2 -I Native/Realtime/include Tests/WorkerBridgeTests.c -o .build/audio-tests/worker-bridge
.build/audio-tests/worker-bridge
clang -O1 -I Native/Realtime/include Native/Realtime/PluginWorkerBridge.c Tests/PluginWorkerLifecycleTests.c -o .build/audio-tests/plugin-worker-lifecycle
.build/audio-tests/plugin-worker-lifecycle "$TASK_ROOT/.build/plugin-host"

ENGINE_TEST_SOURCES=(Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/Resampler.swift Sources/AudioEngine/AudioBufferIO.swift Sources/AudioEngine/AudioDeviceManager.swift Sources/AudioEngine/AudioDeviceIO.swift Sources/AudioEngine/DSPProcessor.swift Sources/AudioEngine/ParametricEQ.swift Sources/AudioEngine/InputPadDSP.swift Sources/AudioEngine/AudioRecorderPlayer.swift Sources/AudioEngine/PlaybackStreamer.swift Sources/AudioEngine/DAWDuplexTransport.swift Sources/AudioEngine/LatencyCompensation.swift Sources/AudioEngine/PluginInserts.swift Sources/AudioEngine/SidechainRouting.swift Sources/AudioEngine/AudiomeeterEngine.swift Sources/AudioEngine/SpectrumAnalysis.swift Sources/AudioEngine/EngineDiagnostics.swift)
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE_TEST_SOURCES[@]}" Tests/MixerLatencyTests.swift -o .build/audio-tests/mixer-latency
.build/audio-tests/mixer-latency
.build/audio-tests/mixer-latency --virtual
.build/audio-tests/mixer-latency --aux2
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE_TEST_SOURCES[@]}" Tests/BusProcessingTests.swift -o .build/audio-tests/bus-processing
.build/audio-tests/bus-processing
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE_TEST_SOURCES[@]}" Tests/BusRoutingTests.swift -o .build/audio-tests/bus-routing
.build/audio-tests/bus-routing
.build/audio-tests/bus-routing --b2
.build/audio-tests/bus-routing --b3
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE_TEST_SOURCES[@]}" Tests/SidechainRoutingTests.swift -o .build/audio-tests/sidechain-routing
.build/audio-tests/sidechain-routing
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE_TEST_SOURCES[@]}" Tests/PartRoutingTests.swift -o .build/audio-tests/part-routing
.build/audio-tests/part-routing
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE_TEST_SOURCES[@]}" Tests/RealtimeSafetyTests.swift -o .build/audio-tests/realtime-safety
.build/audio-tests/realtime-safety
swiftc Sources/Localization/*.swift Sources/AudioEngine/AudioTypes.swift Sources/State/MIDIMapping.swift Tests/MIDIMappingTests.swift -o .build/audio-tests/midi-mapping
.build/audio-tests/midi-mapping
swiftc Sources/Localization/*.swift Sources/AudioEngine/AudioTypes.swift Sources/State/DesktopControlsPreferences.swift Sources/State/MacroScenes.swift Tests/MacroScriptTests.swift -o .build/audio-tests/macro-script
.build/audio-tests/macro-script
swiftc Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/DAWDuplexTransport.swift Tests/DAWDuplexHALTests.swift -o .build/audio-tests/hal-duplex
if [ "${VM_TEST_DUPLEX_HAL:-0}" = 1 ]; then
    if pgrep -x Audiomeeter >/dev/null; then
        echo "Quit Audiomeeter before VM_TEST_DUPLEX_HAL=1: the test needs exclusive B1 return ownership." >&2
        exit 1
    fi
    .build/audio-tests/hal-duplex
    .build/audio-tests/hal-duplex AudiomeeterAUX_UID
fi

# Opt-in soak of real installed VST3 plugins through the production worker path, e.g.
#   VM_TEST_INSTALLED_PLUGINS="$HOME/Library/Audio/Plug-Ins/VST3/StemSep RT.vst3:..." Tests/run_audio_tests.sh
# Copy bundles elsewhere first if they may be reinstalled meanwhile. Plugins that open
# audio devices (VSTAudioOut) touch the real system and are not suitable.
if [ -n "${VM_TEST_INSTALLED_PLUGINS:-}" ]; then
    swiftc -O Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift "${SWIFT_FLAGS[@]}" Sources/AudioEngine/AudioTypes.swift Sources/AudioEngine/LatencyCompensation.swift Sources/AudioEngine/PluginInserts.swift Tests/InstalledPluginSoakTests.swift -o .build/audio-tests/installed-plugin-soak
    IFS=: read -r -a VM_SOAK_PLUGINS <<< "$VM_TEST_INSTALLED_PLUGINS"
    .build/audio-tests/installed-plugin-soak "${VM_SOAK_PLUGINS[@]}"
fi
