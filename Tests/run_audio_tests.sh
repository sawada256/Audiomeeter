#!/bin/bash
# Builds and runs the audio tests.
#   Tests/run_audio_tests.sh                 everything
#   Tests/run_audio_tests.sh parametric-eq   only the named tests (see TESTS and TIMED below)
# Independent tests run at the same time (VM_TEST_JOBS, default 4). Tests that measure time
# or start plugin workers run one by one afterwards. Logs: .build/audio-tests/logs/<name>.log
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELF="$TASK_ROOT/Tests/$(basename "$0")"
cd "$TASK_ROOT"
OUT=.build/audio-tests
E=Sources/AudioEngine
L10N=(Sources/Localization/Localization.swift Sources/Localization/EnglishCatalog.swift Sources/Localization/JapaneseCatalog.swift)
MODULE_MAP="$TASK_ROOT/.build/arm64-apple-macosx/debug/VMNative.build/module.modulemap"
SWIFT_FLAGS=($OUT/worker.o -Xcc "-fmodule-map-file=$MODULE_MAP" $OUT/native.o)
DSP=($E/AudioTypes.swift $E/RingBuffer.swift $E/DSPProcessor.swift $E/ParametricEQ.swift $E/InputPadDSP.swift)
ANALYSIS=($E/SpectrumAnalysis.swift $E/BusAnalysisTap.swift)
ENGINE=("${DSP[@]}" "${ANALYSIS[@]}" $E/Resampler.swift $E/AudioBufferIO.swift $E/AudioDeviceManager.swift $E/AudioDeviceIO.swift $E/AudioRecorderPlayer.swift $E/PlaybackStreamer.swift $E/DAWDuplexTransport.swift $E/LatencyCompensation.swift $E/PluginInserts.swift $E/SidechainRouting.swift $E/AudiomeeterEngine.swift $E/EngineDiagnostics.swift)
HAL=(-Wno-format-extra-args -framework CoreAudio -framework CoreFoundation -framework Accelerate)

TESTS=(localization desktop-controls device-choices layout-window-frame media-capture pad-spectrum parametric-eq dsp-review bus-analysis music playback drift resampler-quality driver-trim hal-trim driver-duplex driver-on-demand virtual-device-publisher
       mixer-latency bus-processing bus-routing sidechain-routing part-routing engine-review rest-paths meter-points midi-mapping macro-script hal-duplex)
TIMED=(regression recorder-lifecycle plugin-worker synchronous-inserts plugin-load worker-bridge plugin-worker-lifecycle realtime-safety low-latency-hal installed-plugin-soak)

engine_test() { swiftc "${L10N[@]}" -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE[@]}" "Tests/$2" -o "$OUT/$1"; }

run_test() {
    local bin="$OUT/$1"
    case "$1" in
    localization) swiftc "${L10N[@]}" Tests/LocalizationTests.swift -o "$bin"; "$bin" ;;
    desktop-controls) swiftc "${L10N[@]}" Sources/State/DesktopControlsPreferences.swift Tests/DesktopControlsTests.swift -o "$bin"; "$bin" ;;
    device-choices) swiftc "${SWIFT_FLAGS[@]}" "${L10N[@]}" $E/AudioTypes.swift Sources/State/DeviceChoices.swift Tests/DeviceChoicesTests.swift -o "$bin"; "$bin" ;;
    layout-window-frame) swiftc Sources/State/LayoutWindowFrame.swift Tests/LayoutWindowFrameTests.swift -o "$bin"; "$bin" ;;
    media-capture) swiftc "${L10N[@]}" Sources/State/DesktopControlsPreferences.swift Sources/State/MediaKeyCapture.swift Tests/MediaCaptureLifecycleTests.swift -o "$bin"; "$bin" ;;
    pad-spectrum) swiftc -O "${SWIFT_FLAGS[@]}" "${L10N[@]}" "${DSP[@]}" $E/SpectrumAnalysis.swift Tests/PadSpectrumTests.swift -o "$bin"; "$bin" ;;
    parametric-eq) swiftc -O "${SWIFT_FLAGS[@]}" "${L10N[@]}" "${DSP[@]}" Tests/ParametricEQTests.swift -o "$bin"; "$bin" ;;
    dsp-review) swiftc -O "${SWIFT_FLAGS[@]}" "${L10N[@]}" "${DSP[@]}" Tests/DSPReviewTests.swift -o "$bin"; "$bin" ;;
    bus-analysis) # "$bin --benchmark" prints the CPU cost per bus.
        swiftc -O "${SWIFT_FLAGS[@]}" "${L10N[@]}" $E/AudioTypes.swift $E/RingBuffer.swift "${ANALYSIS[@]}" $E/VUBallistics.swift $E/ScaledMeter.swift $E/LoudnessMeter.swift $E/StereoImageAnalyzer.swift $E/MusicAnalyzer.swift $E/BusAnalyzer.swift Tests/BusAnalysisTests.swift -o "$bin"; "$bin" ;;
    music) swiftc -O $E/MusicAnalyzer.swift Tests/MusicAnalyzerTests.swift -o "$bin"; "$bin" ;;
    playback) swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/RingBuffer.swift Tests/PlaybackBufferTests.swift -o "$bin"; "$bin" ;;
    drift) swiftc "${L10N[@]}" -O "${SWIFT_FLAGS[@]}" $E/RingBuffer.swift $E/Resampler.swift Tests/LongRunClockDriftTests.swift -o "$bin"; "$bin" ;;
    resampler-quality) swiftc -O "${SWIFT_FLAGS[@]}" "${L10N[@]}" $E/RingBuffer.swift $E/Resampler.swift Tests/ResamplerQualityTests.swift -o "$bin"; "$bin" ;;
    regression)
        swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" "${DSP[@]}" $E/AudioBufferIO.swift $E/Resampler.swift $E/AudioRecorderPlayer.swift $E/PlaybackStreamer.swift Tests/AudioRegressionTests.swift -o "$bin"
        "$bin" "$TASK_ROOT/$OUT" "$TASK_ROOT/.build/plugin-host" ;;
    recorder-lifecycle) swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AudioTypes.swift $E/RingBuffer.swift $E/AudioRecorderPlayer.swift $E/PlaybackStreamer.swift Tests/RecorderLifecycleTests.swift -o "$bin"; "$bin" ;;
    driver-trim) clang -O2 "${HAL[@]}" Tests/DriverTrimTests.c -o "$bin"; "$bin" ;;
    hal-trim) # Opt-in: needs the revised installed driver.
        swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AppTrimTransport.swift Tests/AppTrimHALTests.swift -o "$bin"
        if [ "${VM_TEST_INSTALLED_HAL:-0}" = 1 ]; then "$bin"; fi ;;
    driver-duplex) clang -O2 "${HAL[@]}" Tests/DriverDuplexTests.c -o "$bin"; "$bin" ;;
    driver-on-demand)
        for duplex in 1 0; do # AUX2 and B3
            clang -O2 -DVM_DAW_DUPLEX=$duplex "${HAL[@]}" Tests/DriverOnDemandTests.c -o "$bin"; "$bin"
        done ;;
    virtual-device-publisher)
        swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AudioTypes.swift $E/AudioDeviceManager.swift $E/VirtualDevicePublisher.swift Tests/VirtualDevicePublisherTests.swift -o "$bin"; "$bin"
        # Opt-in: needs the installed drivers and changes the Mac's device list for a few seconds.
        if [ "${VM_TEST_ON_DEMAND_HAL:-0}" = 1 ]; then "$bin" --installed; fi ;;
    plugin-worker) swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AudioTypes.swift $E/LatencyCompensation.swift $E/PluginInserts.swift Tests/PluginWorkerTests.swift -o "$bin"; "$bin" ;;
    synchronous-inserts) # "$bin --benchmark [plugin.vst3 ...]" prints the time spent in the callback.
        swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AudioTypes.swift $E/LatencyCompensation.swift $E/PluginInserts.swift Tests/SynchronousInsertTests.swift -o "$bin"; "$bin" ;;
    plugin-load) # Opens small editor windows and checks that they take focus for about a minute; VM_TEST_SKIP_FOCUS=1 leaves the focus checks out.
        swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AudioTypes.swift $E/LatencyCompensation.swift $E/PluginInserts.swift $E/PluginCatalog.swift Tests/PluginLoadTests.swift -o "$bin"; "$bin" ;;
    worker-bridge) clang -O2 -I Native/Realtime/include Tests/WorkerBridgeTests.c -o "$bin"; "$bin" ;;
    plugin-worker-lifecycle) clang -O1 -I Native/Realtime/include Native/Realtime/PluginWorkerBridge.c Tests/PluginWorkerLifecycleTests.c -o "$bin"; "$bin" "$TASK_ROOT/.build/plugin-host" ;;
    mixer-latency) engine_test "$1" MixerLatencyTests.swift; "$bin"; "$bin" --virtual; "$bin" --aux2 ;;
    bus-processing) engine_test "$1" BusProcessingTests.swift; "$bin" ;;
    bus-routing) engine_test "$1" BusRoutingTests.swift; "$bin"; "$bin" --b2; "$bin" --b3 ;;
    sidechain-routing) engine_test "$1" SidechainRoutingTests.swift; "$bin" ;;
    part-routing) engine_test "$1" PartRoutingTests.swift; "$bin" ;;
    engine-review) engine_test "$1" EngineReviewTests.swift; "$bin" ;;
    meter-points) engine_test "$1" MeterPointTests.swift; "$bin" ;;
    rest-paths) # Optimised: compares minutes of audio from two engines.
        swiftc -O "${L10N[@]}" -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE[@]}" Tests/RestPathTests.swift -o "$bin"; "$bin" ;;
    realtime-safety) engine_test "$1" RealtimeSafetyTests.swift; "$bin" ;;
    low-latency-hal) # Opt-in: measures the real delay through two unused loopback devices for about 50 s.
        # Optimised like the app: without it the clock correction alone takes milliseconds.
        swiftc -O "${L10N[@]}" -DVM_AUDIO_TESTS "${SWIFT_FLAGS[@]}" "${ENGINE[@]}" Tests/LowLatencyHALTests.swift -o "$bin"
        if [ "${VM_TEST_LOOPBACK_HAL:-0}" = 1 ]; then "$bin"; fi ;;
    midi-mapping) swiftc "${L10N[@]}" $E/AudioTypes.swift Sources/State/MIDIMapping.swift Tests/MIDIMappingTests.swift -o "$bin"; "$bin" ;;
    macro-script) swiftc "${L10N[@]}" $E/AudioTypes.swift Sources/State/DesktopControlsPreferences.swift Sources/State/MacroScenes.swift Tests/MacroScriptTests.swift -o "$bin"; "$bin" ;;
    hal-duplex)
        swiftc "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/DAWDuplexTransport.swift Tests/DAWDuplexHALTests.swift -o "$bin"
        if [ "${VM_TEST_DUPLEX_HAL:-0}" = 1 ]; then
            if pgrep -x Audiomeeter >/dev/null; then echo "Quit Audiomeeter before VM_TEST_DUPLEX_HAL=1: the test needs exclusive B1 return ownership." >&2; exit 1; fi
            "$bin"; "$bin" AudiomeeterAUX_UID
        fi ;;
    installed-plugin-soak)
        # Opt-in soak of real installed VST3 plugins through the production worker path, e.g.
        #   VM_TEST_INSTALLED_PLUGINS="$HOME/Library/Audio/Plug-Ins/VST3/StemSep RT.vst3:..." Tests/run_audio_tests.sh
        # Copy bundles elsewhere first if they may be reinstalled meanwhile. Plugins that open
        # audio devices (VSTAudioOut) touch the real system and are not suitable.
        if [ -n "${VM_TEST_INSTALLED_PLUGINS:-}" ]; then
            swiftc -O "${L10N[@]}" "${SWIFT_FLAGS[@]}" $E/AudioTypes.swift $E/LatencyCompensation.swift $E/PluginInserts.swift Tests/InstalledPluginSoakTests.swift -o "$bin"
            IFS=: read -r -a soak <<< "$VM_TEST_INSTALLED_PLUGINS"; "$bin" "${soak[@]}"
        fi ;;
    *) echo "Unknown test: $1" >&2; exit 2 ;;
    esac
}

# One test in its own process, started below.
if [ "${1:-}" = --one ]; then
    log="$OUT/logs/$2.log"; start=$SECONDS
    # A subshell of its own: "set -e" is ignored inside an if condition.
    set +e; ( set -e; run_test "$2" ) > "$log" 2>&1; status=$?; set -e
    if [ $status = 0 ]; then echo "ok    $2 ($((SECONDS - start)) s)"; else echo "FAIL  $2 (exit $status, $log)"; tail -30 "$log" | sed 's/^/      /'; fi
    exit $status
fi

mkdir -p $OUT/logs
if [ ! -d .build/dependencies/JUCE ]; then ./build_plugin_host.sh; fi
swift build > $OUT/build.log 2>&1 || { tail -30 $OUT/build.log; exit 1; }
clang -c Native/Realtime/VMNative.c -I Native/Realtime/include -o $OUT/native.o
clang -c Native/Realtime/PluginWorkerBridge.c -I Native/Realtime/include -o $OUT/worker.o

selected() { # The members of "$@" that were asked for; all of them without a request.
    local name wanted
    for name in "$@"; do
        if [ ${#REQUEST[@]} = 0 ]; then echo "$name"; else for wanted in "${REQUEST[@]}"; do if [ "$wanted" = "$name" ]; then echo "$name"; fi; done; fi
    done
}
REQUEST=("$@")
for name in ${REQUEST[@]+"${REQUEST[@]}"}; do case " ${TESTS[*]} ${TIMED[*]} " in *" $name "*) ;; *) echo "Unknown test: $name" >&2; exit 2 ;; esac; done
timed=$(selected "${TIMED[@]}")
if [ -n "$timed" ]; then
    { cmake -S Native/PluginHost -B .build/plugin-host -DJUCE_SOURCE="$TASK_ROOT/.build/dependencies/JUCE" -DCMAKE_BUILD_TYPE=Release -DVM_BUILD_TEST_PLUGIN=ON
      cmake --build .build/plugin-host --parallel 4; } > $OUT/plugin-build.log 2>&1 || { tail -30 $OUT/plugin-build.log; exit 1; }
fi
failed=0
selected "${TESTS[@]}" | xargs -P "${VM_TEST_JOBS:-4}" -n 1 "$SELF" --one || failed=1
if [ -n "$timed" ]; then echo "$timed" | xargs -n 1 "$SELF" --one || failed=1; fi
if [ $failed = 0 ]; then echo "All audio tests passed"; else echo "Some audio tests failed" >&2; fi
exit $failed
