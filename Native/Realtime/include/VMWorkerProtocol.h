#pragma once
#include <stdint.h>
#define VMW_FRAMES 4096
#define VMW_PACKETS 4
#define VMW_MAX_LATENCY 262144
#define VMW_MIDI_EVENTS 512
#define VMW_PARAM_EVENTS 256
// Para-out: a plugin that splits its input publishes the parts on auxiliary
// output buses (the audiocore::paraout convention). Four covers the realistic
// case -- a four-stem separator -- at 128 KB per packet.
#define VMW_MAX_PARTS 4
#define VMW_PART_NAME 32
// Bumped when the shared layout changes: a stale worker binary must not attach.
#define VMW_MAGIC UINT64_C(0x564d57524b303036)
// Atomic accesses use Clang __atomic builtins in both C and C++ (same ABI).
typedef struct {
    uint64_t sequence;
    uint32_t state; // 0 free, 1 submitted, 2 processing, 3 complete
    uint32_t frames; // frames in this packet: the quantum, or fewer in the synchronous mode
    float input[VMW_FRAMES*2];
    float side[VMW_FRAMES*2];
    float output[VMW_FRAMES*2];
    // Auxiliary output buses, interleaved stereo, one block each. Written by the
    // worker every block: `partCount` of them carry audio, the rest are stale.
    float parts[VMW_FRAMES*2*VMW_MAX_PARTS];
} VMWorkerPacket;
typedef struct { uint32_t index; float value; } VMWorkerParameter;
typedef struct {
    uint64_t magic;
    uint32_t quantum, ready; // 0 loading, 1 ready, 2 failed
    uint32_t latency, sideChannels;
    uint32_t partCount;                        // worker -> host: enabled aux output buses
    char partNames[VMW_MAX_PARTS][VMW_PART_NAME];
    uint64_t editorCommand, snapshotCommand, snapshotAck, editorAck;
    uint64_t resetCommand;       // host -> worker: clear the plugin's internal buffers before the next block
    uint32_t synchronous;        // host -> worker: the host waits for each packet, wake it when done
    uint32_t bypass;             // host -> worker: 1 = latency-preserving (soft) bypass
    uint32_t hasBypassParameter; // worker -> host: plugin exposes a VST3 bypass parameter
    uint32_t renderMicros;       // worker -> host: last processing time
    uint32_t touchedSerial;      // worker -> host: increments when the plugin UI changes a parameter
    uint32_t touchedParameter;
    uint32_t tailFrames;         // worker -> host: how long the plugin sounds after its input; UINT32_MAX = endless
    uint32_t editorVisible;      // worker -> host: the plugin's window is open
    uint32_t midiWrite, midiRead; // SPSC: host MIDI thread -> worker render thread
    uint32_t midi[VMW_MIDI_EVENTS]; // status | data1 << 8 | data2 << 16
    uint32_t parameterWrite, parameterRead; // SPSC: host main thread -> worker render thread
    VMWorkerParameter parameters[VMW_PARAM_EVENTS];
    VMWorkerPacket packets[VMW_PACKETS];
} VMWorkerShared;
