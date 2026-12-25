[日本語](USAGE.ja.md) | [English](USAGE.en.md) · [Home](../README.md)

# User guide

## First sound

1. Follow [Installation](INSTALL.en.md), installing the app and HAL drivers as needed. Start at a low listening level.
2. Select your speakers/interface using the "A1" button in the master section.
3. Choose Audiomeeter VAIO for VAIO and Audiomeeter AUX for AUX. Select Audiomeeter VAIO as the macOS output to feed system audio into VAIO.
4. Enable VAIO → A1, unmute both strips and adjust their faders.
5. Select Audiomeeter B1 as the input of a call/recording app; enable B1 on each source you want to send.

A1–A3 are hardware outputs; B1/B2 are virtual sends. Route three hardware inputs and VAIO/AUX to these five outputs. Input solo, mute, PAN, EQ and dynamics are also available.

## DAWs and internal routing

For a DAW requiring one input/output device, choose Audiomeeter VAIO: DAW playback feeds VAIO and DAW recording receives B1. AUX similarly pairs with B2. This does not combine the physical A1 device itself. A separate Studio aggregate device is unnecessary.

B1/B2 can also be selected as internal input sources. Sending a return back to itself can create feedback. To record system audio in a DAW, send VAIO → B1 and use AUX or another separate path for DAW playback.

## Inserts and sidechains

Right-click INSERT to open the rack, scan installed plugins and select an ARM64 VST3 by name. Standard VST3 locations are scanned; the plugin's own activation remains necessary. Hardware inputs, VAIO/AUX and output buses support PRE/POST effects.

Each plugin runs in its own process ("AM Plugin Worker" in Activity Monitor). It never appears in the Dock or the app switcher, even while its editor is open. If an editor ends up behind other windows, press Edit again to bring it to the front. ⌘W and ⌘Q only hide the editor; the plugin keeps running. The rack shows when a plugin is slow to load, and latency-matched dry audio passes meanwhile. If a plugin is waiting in a window of its own, such as an activation dialog, Edit brings that window to the front. A crashed plugin restarts automatically, but not after three failures in a row; use Reload to start it again.

Left-click the INSERT heading to bypass the chain (choose full or soft for this in Settings → Plugins; the default is full, and either way the plugins stay loaded); left-click an effect preview to bypass that effect; right-click it to open its editor. Use the rack to add, remove, reorder or edit effects. These edits and sidechain changes apply without stopping audio.

### Para-out (sending each stem to its own bus)

A plugin that splits its input into parts, such as a source separator, can publish each part on its own output bus (the AudioCore `audiocore::paraout` convention). Audiomeeter recognizes such a plugin and shows a **destination picker per part** in the rack. The default is "Not sent", so ordinary effects look and behave as before.

Sends are **pre-fader**: a part muted in the plugin still reaches its destination. The plugin's main output (Mix) continues down the strip or bus the insert sits on.

Example: put StemSep RT on the AUX strip, send only the vocals to B1 and the rest to B2.

1. Insert StemSep RT in the rack and, under "Para-out (send to)", choose `Vocals` → **B1** and `Drums` / `Bass` / `Other` → **B2**.
2. If the main output should not pass through, turn down StemSep RT's four faders (the sends are pre-fader, so B1 / B2 are unaffected).
3. Assign B1 to a calling app, B2 to a streaming app, and so on.

The destination bus receives a part in the **same block** as the insert that produced it, with no extra block of delay and aligned with the main output. Up to four parts are supported. A bus insert cannot send to its own bus.

An input strip (for example AUX) can also be a destination. The part joins that strip's input and goes through its EQ, inserts and A1–B2 routing, so you can, for example, send only the vocals to AUX, process them with AUX's inserts and output them on B1. Combinations that would form a loop (such as two inserts sending to each other's strips) cannot be selected.

There are two bypass kinds. **Soft** (gray) uses the plugin's own VST3 bypass (or latency-matched dry audio) and keeps delay compensation unchanged. **Full** (black) removes the plugin from the path and its latency from compensation. Choose the click behavior under Settings → Plugins; Option-click uses the other kind. The rack also sets MIDI input to the plugin (off, all channels or one channel) and MIDI assignment of parameters. Crashed or overloaded plugins restart automatically by default (not after three failures in a row). Closing an editor leaves processing active. A plugin whose input and output have been silent for 10 seconds rests: it processes only about once a second until sound, MIDI, a parameter change or opening its editor wakes it at once. Plugins that report an endless tail or make noise of their own never rest. Turn this off under Settings → Plugins; the diagnostics mark resting plugins. Crashes/timeouts fall back to bypass; isolation is not a security sandbox or a guarantee against excessive CPU use.

Sidechains can be unassigned (silence), an input or an output bus. Acyclic routes use the same block; cyclic routes use the preceding block. Block duration is `1000 × frames / sampleRate` ms (about 5.33 ms at 48 kHz/256 frames). Optional main/sidechain alignment delays the main signal to reduce their time difference. Plugin lookahead is additional latency.

## Settings and latency

Settings are grouped into Appearance, General, Audio, Channel Layout, Channel Mapping, Latency, Plugins, Keys and Scrolling, Mini Mixer and MIDI. Sample rate and buffer size are under Audio.

Channel Layout offers Balanced (5 inputs, 5 outputs), Large (7 and 7) and Expanded (8 and 8), or separate choices for hardware inputs (3–5), physical output buses (A1–A3 to A1–A5) and virtual pairs (2–3). The third pair adds the virtual input AUX2 and the virtual output B3; the devices Audiomeeter AUX2 / B3 exist in macOS only meanwhile. They require one installation of the newer driver package that contains them. Hidden strips and buses release their devices and keep their assignment. Inputs and outputs on the A1 device itself are read and written directly in the master callback, without rings or clock correction. Smaller buffers reduce latency but increase CPU/dropout risk; hardware may restrict supported values. Select left/right channels from the device's advertised channel count under Channel Mapping or, for multichannel devices, below the bus header. Mappings are currently saved per bus, not as per-device presets.

### Low-latency mode

Switch it with "Low latency" in the top bar or under Settings → Audio. It shortens the buffer of every device in use (16, 32, 64 or 128 samples, kept within what each device accepts) and reduces the reserve between devices to the minimum. Limiter lookahead and output-bus alignment pause meanwhile. Switching it off restores your settings.

The page estimates the delay, split into input device, handover, plugins and compensation, and output device (A1). Measured through two linked virtual devices at 48 kHz, the round trip was 53.7 ms in normal mode with 512 samples, and 5.3 ms at 64 and 3.3 ms at 32 samples in low-latency mode. Real hardware adds its own conversion time. An input on the A1 device needs no handover and is fastest; each VST3 adds at least one block. If audio drops out, choose the next larger buffer. The handover reserve also grows by itself when a dropout is detected.

"Process plugins in the same block" removes the block of delay that each plugin adds in low-latency mode; the plugin's own latency remains. The mixer waits for the results within the block, so the render times of all plugins add up. A plugin that has not finished after 60% of the block passes the unprocessed sound for that block. If this happens often, choose the next larger low-latency buffer. Requires macOS 14.4 or later; off by default.

### Compensation

Output-bus alignment delays faster buses to match the slowest plugin path. Disable it for independent low-latency monitoring. Plugin latency is shown in samples and milliseconds. Automatic device recovery and launch at login are configurable. The engine stops before the Mac sleeps; after wake it re-reads the device list, rebuilds every input and output stream and resets the plugins' internal buffers. "Restart Audio Engine" performs the same rebuild and also relaunches the plugin worker processes, matching an app relaunch.

## App trims, hotkeys and mini mixer

APPS lists active audio clients of the dedicated VAIO/AUX HAL. Silent/disconnected apps need not appear. Equivalent control is not guaranteed with third-party HAL drivers.

Choose the volume-key/custom-shortcut target and dB step in settings. Media-key capture requires Accessibility permission for Audiomeeter. Optional OS volume locking keeps virtual-device volume at 100%; it is independent of mixer faders.

Double-click a fader or knob to return it to its default (0 dB for faders). The time allowed between the two clicks follows macOS; *Settings → Keys & Scrolling → Double-click* changes it to 0.2–0.7 s inside Audiomeeter only.

Configure always-visible/hold-to-show mode, corner and opacity. Select meters/faders for each of ten strips and optional app trims. Volume/mute hotkeys show the mini mixer for about 1.5 seconds after the last operation. Muted strips use an icon and gray styling. Scroll direction is reversible in settings.

## Recorder and player

Choose the recording source with SRC and format with FMT. Check the source meter before recording, then start/stop recording. The Finder button reveals recordings; the default folder is `~/Music/AudiomeeterRecordings`. Wait for finalization before starting another recording. Load a file into the player and select its destination. Very large playback files can consume substantial memory.

## Mac output and device volume

"Mac output" in the top bar selects where apps play sound (the same setting as Sound in Control Center). "→ VAIO" switches to Audiomeeter VAIO in one tap; press it again to return to the previous output.

Press a bus name such as "A1" to choose its output device; the device's name is shown in the lower half of the same button. "CH" below it shows the left and right channels in use, and can be pressed to change them on devices with more than two. The small "⌄" beside it switches Normal / Mix Down / Mono and is lit unless it is Normal.

The bar under each A1–A5 device name is that device's macOS output volume. The device (driver) applies it last, to everything it plays, Audiomeeter's mix included. That is why speakers set to 0% stay silent after switching to VAIO with A1 on those speakers. B1/B2 share their OS volume with VAIO/AUX, normally held at 100%, so use their faders.

## Macro buttons, scenes, routing matrix and diagnostics

Menu → "Macro Buttons and Scenes…" creates buttons like the original Macro Buttons. Modes: push (run once), toggle and momentary. Toggle buttons with the same group number act as radio buttons. Script example: `Strip[0].A1 = 1; Strip[3].Mute = toggle; Bus[1].Gain -= 3; Scene = "Streaming"; Recorder.Record = 1; Button[2].State = 0`. Indices count from 0 in the visible order (hardware inputs, VAIO, AUX; A1..., B1, B2). Each button can have a key and a MIDI control.

**Scenes** store routing, levels, Mute/Solo, EQ, dynamics and insert states, with a selectable recall scope per item. Devices and channel maps are never changed. Scenes can be recalled from buttons, macros and MIDI; buttons and scenes can be exported to and imported from a JSON file.

"Routing Matrix…" shows every input against every output and toggles routes with a click. "Diagnostics…" shows processing load, deadline overruns, each path's mode (direct or ring + correction), ring underruns and overflows, clock correction (ppm), path latency, per-plugin processing time, late blocks and restarts, and recording drops.

## MIDI controllers

Use Settings → MIDI to assign knobs, faders, buttons and pads to mixer controls. Add an assignment, choose its target and control, press Learn and move the control. A fader's right-click menu also offers MIDI Learn.

- Targets: input strips (fader, Mute/Solo, A1–B2 routing, PAN, PAD X/Y, COMP/GATE, 3-band EQ), output buses (fader, Mute, EQ, LIMIT), the recorder (record, play/pause, stop), VST3 parameters (from the list, or the one last moved in the plugin editor), macro buttons and scene recall.
- Messages: CC, notes and pitch bend (Mackie-style 14-bit faders), from every connected MIDI input.
- Value formats: absolute, relative (1/127, two's complement) and relative (64 center). Absolute controls with Pickup take effect only after reaching the current value.
- Buttons: toggle on each press, or follow the value (127 = ON).
- MIDI feedback to motor faders or LEDs is not implemented yet.

## Meters and music analysis

An analog VU meter sits between LIMIT and the fader of each output bus. Hide it under Settings → Appearance; nothing is computed while it is hidden. Click it to open the meter page, where the buttons at the top select the bus.

Choose where the meters **measure** at the top of the meter page or under Settings → Appearance. The choice applies to the meters of all channels, the VU meters and the meter page: input (unprocessed), after PRE inserts, after EQ, after fader, after LIMIT, after POST inserts, or final output (default), listed in the processing order of the output buses. Before the fader, meters move whatever the fader and Mute do. For input channels, After EQ includes the PAD and COMP/GATE; they have no limiter, so After LIMIT equals After fader. The red LIMIT display and the recorder's source meter do not depend on this choice.

Meters are computed only while they can be seen. They stop when the window is closed, minimised or covered by others.

- **VU**: choose the 0 VU reference, the pad and the needle ballistics.
- **Loudness**: momentary, short-term and integrated LUFS, range (LRA), true peak and the distance to a chosen target.
- **Levels, stereo, spectrum**: peak/RMS, image and phase correlation, and frequency content.
- **BPM / KEY / TUNER**: tempo and key appear after about five seconds of music. Double and half tempo are listed too, and the key comes with its Camelot number for DJs. Click the row to start afresh. The tuner reacts to single notes, not chords (A4 = 440 Hz). All of these are estimates and can be wrong for pieces with free tempo or key changes.

## EQ, pads and output modes

See [EQ/pads/spectrum](PADS_SPECTRUM.en.md) and [output processing/limiter](OUTPUT_BUS.en.md). Language settings affect app-owned UI. OS dialogs and third-party editors follow their providers.
