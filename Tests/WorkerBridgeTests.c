// Host-side worker transport (PluginWorkerBridge.c) against an in-process fake worker,
// so packet handling is deterministic: the test "renders" submitted packets itself.
#include "../Native/Realtime/PluginWorkerBridge.c"
#include <assert.h>
#include <stdio.h>
#include <mach/mach_time.h>

static char path[4][512], semaphore[4][64];
// Completes every submitted packet: output = input * 0.5, and records the side input.
static float lastSide[VMW_FRAMES*2];
static void render(VMWorkerProxy* p) {
    for (int i = 0; i < VMW_PACKETS; ++i) {
        VMWorkerPacket* packet = &p->shared->packets[i];
        if (__atomic_load_n(&packet->state, __ATOMIC_ACQUIRE) != 1) continue;
        for (uint32_t s = 0; s < p->quantum*2; ++s) { packet->output[s] = packet->input[s]*.5f; lastSide[s] = packet->side[s]; }
        __atomic_store_n(&packet->state, 3, __ATOMIC_RELEASE);
    }
}
static VMWorkerProxy* open_proxy_at(int slot, int quantum) {
    snprintf(path[slot], sizeof path[slot], "%s/vmw-bridge-test-%d-%d", getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp", (int)getpid(), slot);
    snprintf(semaphore[slot], sizeof semaphore[slot], "/vmw-bt-%d-%d", (int)getpid(), slot);
    unlink(path[slot]); sem_unlink(semaphore[slot]);
    VMWorkerProxy* p = vmw_open(path[slot], semaphore[slot], quantum, 48000);
    assert(p);
    __atomic_store_n(&p->shared->ready, 1, __ATOMIC_RELEASE);
    return p;
}
static VMWorkerProxy* open_proxy(int quantum) { return open_proxy_at(0, quantum); }
static void close_proxy_at(int slot, VMWorkerProxy* p) { vmw_close(p); unlink(path[slot]); sem_unlink(semaphore[slot]); }
static void close_proxy(VMWorkerProxy* p) { close_proxy_at(0, p); }

// The frame-by-frame transport this file replaced, kept as the bit-exact reference.
// Nonblocking RT transport. Late/crashed workers produce a latency-matched dry signal.
// `parts`, when given, receives the plugin's para-out buses for this block:
// `VMW_MAX_PARTS` stereo blocks of `frames`, one after another. They are silent
// whenever the dry path is in use (late worker, fault, not ready), because a
// part has no dry equivalent to fall back to.
static void ref_process_parts(void* handle,float* audio,const float* side,float* parts,int frames) {
    VMWorkerProxy* p=handle;
    if(!p||frames<=0) { if(parts&&frames>0) memset(parts,0,(size_t)VMW_MAX_PARTS*(size_t)frames*2*sizeof(float)); return; }
    const uint64_t dryCapacity=VMW_MAX_LATENCY+VMW_FRAMES+1;
    uint32_t intrinsic=__atomic_load_n(&p->shared->latency,__ATOMIC_ACQUIRE);
    if(intrinsic>VMW_MAX_LATENCY) { vmw_set_fault(p,4);intrinsic=VMW_MAX_LATENCY; }
    uint64_t delay=p->quantum+intrinsic;
    for(int frame=0;frame<frames;++frame) {
        if(p->offset==0) {
            p->wet=0;
            if(p->dryPosition>=p->quantum) {
                uint64_t expected=p->sequence-1;
                VMWorkerPacket* packet=&p->shared->packets[expected%VMW_PACKETS];
                if(!vmw_fault(p)&&__atomic_load_n(&packet->state,__ATOMIC_ACQUIRE)==3&&packet->sequence==expected) {
                    memcpy(p->output,packet->output,p->quantum*2*sizeof(float));
                    if(parts) memcpy(p->partOutput,packet->parts,(size_t)VMW_MAX_PARTS*p->quantum*2*sizeof(float));
                    __atomic_store_n(&packet->state,0,__ATOMIC_RELEASE);p->wet=1;p->misses=0;
                } else if(vmw_ready(p)==1&&!vmw_fault(p)) {
                    atomic_fetch_add(&p->late,1);
                    if(!p->grace&&++p->misses>=p->missLimit) vmw_set_fault(p,3);
                }
                if(p->grace) --p->grace;
            }
        }
        uint32_t o=p->offset*2;
        uint64_t write=(p->dryPosition%dryCapacity)*2;
        uint64_t read=((p->dryPosition+dryCapacity-delay)%dryCapacity)*2;
        for(int channel=0;channel<2;++channel) {
            float value=audio[frame*2+channel];
            p->input[o+channel]=isfinite(value)?value:0;
            // Sanitised like the main input: a NaN would poison the plugin's filters for good.
            float sideValue=side?side[frame*2+channel]:0;
            p->side[o+channel]=isfinite(sideValue)?sideValue:0;
            p->dry[write+channel]=p->input[o+channel];
            float result=p->wet?p->output[o+channel]:p->dry[read+channel];
            audio[frame*2+channel]=isfinite(result)?result:0;
            if(parts) {
                for(int part=0;part<VMW_MAX_PARTS;++part) {
                    // Stride is the quantum, not VMW_FRAMES: that is how the worker packs
                    // the packet, and reading it as if the blocks were full-size
                    // put every part after the first in the wrong place.
                    float value=p->wet?p->partOutput[(size_t)part*p->quantum*2+o+channel]:0;
                    parts[((size_t)part*(size_t)frames+(size_t)frame)*2+channel]=isfinite(value)?value:0;
                }
            }
        }
        ++p->dryPosition;
        if(++p->offset==p->quantum) {
            VMWorkerPacket* packet=&p->shared->packets[p->sequence%VMW_PACKETS];
            uint32_t state=__atomic_load_n(&packet->state,__ATOMIC_ACQUIRE);
            if(state==3) { __atomic_store_n(&packet->state,0,__ATOMIC_RELEASE);state=0; }
            if(state==0&&vmw_ready(p)==1&&!vmw_fault(p)) {
                packet->sequence=p->sequence;
                memcpy(packet->input,p->input,p->quantum*2*sizeof(float));
                memcpy(packet->side,p->side,p->quantum*2*sizeof(float));
                __atomic_store_n(&packet->state,1,__ATOMIC_RELEASE);sem_post(p->wake);
            }
            ++p->sequence;p->offset=0;
        }
    }
}

// Deterministic fake worker for the comparison: renders every submitted packet with a
// fixed transfer (including occasional NaNs, which the transport must scrub), or none.
static void render_reference(VMWorkerProxy* p, int poison) {
    while (sem_trywait(p->wake) == 0) {}
    for (int i = 0; i < VMW_PACKETS; ++i) {
        VMWorkerPacket* packet = &p->shared->packets[i];
        if (__atomic_load_n(&packet->state, __ATOMIC_ACQUIRE) != 1) continue;
        for (uint32_t s = 0; s < p->quantum*2; ++s) {
            packet->output[s] = packet->input[s]*.5f + packet->side[s]*.25f;
            for (int part = 0; part < VMW_MAX_PARTS; ++part) packet->parts[(size_t)part*p->quantum*2 + s] = packet->input[s]*(float)(part + 1)*.1f;
        }
        if (poison) { packet->output[1] = NAN; packet->parts[3] = INFINITY; }
        __atomic_store_n(&packet->state, 3, __ATOMIC_RELEASE);
    }
}
static uint64_t rng = 88172645463325252ull;
static uint32_t next(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return (uint32_t)(rng >> 11); }
static void same_state(VMWorkerProxy* a, VMWorkerProxy* b) {
    assert(a->offset == b->offset && a->wet == b->wet && a->fault == b->fault && a->misses == b->misses);
    assert(a->sequence == b->sequence && a->dryPosition == b->dryPosition && a->grace == b->grace);
    assert(atomic_load(&a->late) == atomic_load(&b->late));
    for (int i = 0; i < VMW_PACKETS; ++i) assert(a->shared->packets[i].state == b->shared->packets[i].state && a->shared->packets[i].sequence == b->shared->packets[i].sequence);
}
static void compare_with_reference(int quantum, int maxFrames, int steps, int bigLatency) {
    VMWorkerProxy* a = open_proxy_at(1, quantum); VMWorkerProxy* b = open_proxy_at(2, quantum);
    size_t capacity = (size_t)maxFrames*2;
    float* audioA = malloc(capacity*sizeof(float)); float* audioB = malloc(capacity*sizeof(float)); float* side = malloc(capacity*sizeof(float));
    float* partsA = malloc(capacity*VMW_MAX_PARTS*sizeof(float)); float* partsB = malloc(capacity*VMW_MAX_PARTS*sizeof(float));
    for (int step = 0; step < steps; ++step) {
        int frames = 1 + (int)(next() % (uint32_t)maxFrames);
        if (next() % 4 == 0) frames = quantum;
        for (int i = 0; i < frames*2; ++i) {
            audioA[i] = audioB[i] = (float)((int)(next() % 2001) - 1000) / 1000.f;
            side[i] = (float)((int)(next() % 2001) - 1000) / 2000.f;
        }
        if (next() % 16 == 0) { audioA[0] = audioB[0] = NAN; side[1] = INFINITY; }
        const int withSide = next() % 3 != 0, withParts = next() % 2 == 0;
        vmw_process_parts(a, audioA, withSide ? side : NULL, withParts ? partsA : NULL, frames);
        ref_process_parts(b, audioB, withSide ? side : NULL, withParts ? partsB : NULL, frames);
        assert(!memcmp(audioA, audioB, (size_t)frames*2*sizeof(float)));
        if (withParts) assert(!memcmp(partsA, partsB, (size_t)frames*2*VMW_MAX_PARTS*sizeof(float)));
        same_state(a, b);
        // Worker and host events, applied identically to both.
        const uint32_t event = next() % 100;
        if (event < 80) { int poison = next() % 10 == 0; render_reference(a, poison); render_reference(b, poison); }
        if (event == 80 || event == 81) { uint32_t latency = bigLatency ? VMW_MAX_LATENCY - next() % 64 : next() % 3000; vmw_seed_latency(a, (int)latency); vmw_seed_latency(b, (int)latency); }
        if (event == 82) { vmw_resync(a); vmw_resync(b); }
        if (event == 83) { vmw_reset(a); vmw_reset(b); }
        if (event == 84) { vmw_arm_grace(a, 0.01); vmw_arm_grace(b, 0.01); }
        if (event == 85 && next() % 4 == 0) { vmw_set_fault(a, 2); vmw_set_fault(b, 2); }
        if (event == 86) { vmw_set_fault(a, 0); vmw_set_fault(b, 0); }
        if (event == 87) { uint32_t big = VMW_MAX_LATENCY + 1; __atomic_store_n(&a->shared->latency, big, __ATOMIC_RELEASE); __atomic_store_n(&b->shared->latency, big, __ATOMIC_RELEASE); }
        same_state(a, b);
    }
    free(audioA); free(audioB); free(side); free(partsA); free(partsB);
    close_proxy_at(1, a); close_proxy_at(2, b);
}

// Fake worker with an echo (240 ms, fading), so its output outlives its input. Returns the blocks rendered.
#define ECHO 11520
typedef struct { float line[ECHO*2]; size_t at; int hum; } Echo;
static int render_echo(VMWorkerProxy* p, Echo* echo) {
    int rendered = 0;
    for (;;) {
        VMWorkerPacket* next = NULL;
        for (int i = 0; i < VMW_PACKETS; ++i) {
            VMWorkerPacket* packet = &p->shared->packets[i];
            if (__atomic_load_n(&packet->state, __ATOMIC_ACQUIRE) == 1 && (!next || packet->sequence < next->sequence)) next = packet;
        }
        if (!next) break;
        for (uint32_t s = 0; s < p->quantum*2; ++s) {
            next->output[s] = next->input[s] + echo->line[echo->at] + next->side[s]*.5f + (echo->hum ? .01f : 0);
            echo->line[echo->at] = next->output[s]*.4f;
            if (++echo->at == ECHO*2) echo->at = 0;
        }
        __atomic_store_n(&p->shared->midiRead, p->shared->midiWrite, __ATOMIC_RELEASE);
        __atomic_store_n(&p->shared->parameterRead, p->shared->parameterWrite, __ATOMIC_RELEASE);
        __atomic_store_n(&next->state, 3, __ATOMIC_RELEASE); ++rendered;
    }
    return rendered;
}
// Runs `blocks` of silence and returns how many of them the worker had to render.
static int idle(VMWorkerProxy* p, Echo* echo, int blocks) {
    int rendered = 0;
    for (int i = 0; i < blocks; ++i) { float audio[512] = {0}; vmw_process(p, audio, NULL, 256); rendered += render_echo(p, echo); }
    return rendered;
}
static void rest_in_silence(void) {
    // Bursts with silences between them that are longer and shorter than the rest needs.
    // The sound must equal that of a worker which never rests.
    VMWorkerProxy* p = open_proxy_at(1, 256); VMWorkerProxy* reference = open_proxy_at(2, 256);
    Echo* a = calloc(1, sizeof *a); Echo* b = calloc(1, sizeof *b);
    vmw_seed_latency(p, 100); vmw_seed_latency(reference, 100);
    int rendered = 0, always = 0, loud = 0; float worst = 0;
    for (int step = 0; step < 24; ++step) {
        const int burst = 1 + (int)(next() % 20), pause = step % 3 == 0 ? 100 : 4000 + (int)(next() % 700);
        for (int block = 0; block < burst + pause; ++block) {
            // Never past the end of a quantum: the worker needs its turn before the result is read.
            int frames = 1 + (int)(next() % 256); if (frames > (int)(256 - p->offset)) frames = (int)(256 - p->offset);
            float x[512], y[512], side[512];
            for (int i = 0; i < frames*2; ++i) {
                x[i] = y[i] = block < burst && step % 4 ? (float)((int)(next() % 2001) - 1000)/1000.f : 0;
                side[i] = block < burst && step % 4 == 0 ? .5f : 0;
            }
            vmw_set_rest_seconds(1); vmw_process(p, x, side, frames); rendered += render_echo(p, a);
            vmw_set_rest_seconds(0); vmw_process(reference, y, side, frames); always += render_echo(reference, b);
            for (int i = 0; i < frames*2; ++i) { worst = fmaxf(worst, fabsf(x[i] - y[i])); loud |= fabsf(y[i]) > .5f; }
        }
    }
    assert(loud && worst < 1e-5f);
    printf("Resting plugin: %d of %d blocks rendered, difference %.1e, %d late\n", rendered, always, worst, (int)vmw_late(p));
    assert(rendered < always*2/3 && vmw_late(p) == 0 && vmw_fault(p) == 0);
    close_proxy_at(2, reference); free(b);

    vmw_set_rest_seconds(1); // 188 blocks; a kept-alive block every 187.
    memset(a, 0, sizeof *a); vmw_reset(p);
    assert(idle(p, a, 180) == 180 && !vmw_resting(p));
    idle(p, a, 200); assert(vmw_resting(p));
    assert(idle(p, a, 1870) == 10);
    // Everything that needs the plugin ends the rest with the next block.
    assert(vmw_midi_push(p, 0x90)); assert(idle(p, a, 20) == 20 && !vmw_resting(p));
    idle(p, a, 200); assert(vmw_resting(p));
    assert(vmw_parameter_push(p, 0, .5f)); assert(idle(p, a, 20) == 20);
    idle(p, a, 200); assert(vmw_resting(p));
    vmw_set_soft_bypass(p, 1); assert(idle(p, a, 20) == 20);
    idle(p, a, 200); assert(vmw_resting(p));
    __atomic_store_n(&p->shared->editorVisible, 1, __ATOMIC_RELEASE); assert(idle(p, a, 500) == 500);
    __atomic_store_n(&p->shared->editorVisible, 0, __ATOMIC_RELEASE);
    idle(p, a, 200); assert(vmw_resting(p));
    // A plugin that starts to sound by itself is noticed by the kept-alive block.
    a->hum = 1; idle(p, a, 200); assert(!vmw_resting(p) && idle(p, a, 500) == 500); a->hum = 0;
    memset(a, 0, sizeof *a); idle(p, a, 250); assert(vmw_resting(p));
    vmw_reset(p); assert(!vmw_resting(p) && idle(p, a, 180) == 180);
    // Its own tail comes on top; an endless one never rests.
    __atomic_store_n(&p->shared->tailFrames, 48000, __ATOMIC_RELEASE); vmw_reset(p); assert(idle(p, a, 370) == 370);
    idle(p, a, 20); assert(vmw_resting(p));
    __atomic_store_n(&p->shared->tailFrames, UINT32_MAX, __ATOMIC_RELEASE); assert(idle(p, a, 1000) == 1000);
    __atomic_store_n(&p->shared->tailFrames, 0, __ATOMIC_RELEASE); idle(p, a, 200); assert(vmw_resting(p));
    vmw_set_rest_seconds(0); assert(idle(p, a, 500) == 500 && vmw_late(p) == 0);
    // A crash during the rest falls back to the dry signal like any other.
    vmw_set_rest_seconds(1); idle(p, a, 250); assert(vmw_resting(p)); vmw_set_fault(p, 2);
    float audio[512]; for (int block = 0; block < 4; ++block) { for (int i = 0; i < 512; ++i) audio[i] = .3f; vmw_process(p, audio, NULL, 256); }
    assert(audio[511] == .3f);
    vmw_set_rest_seconds(0); close_proxy_at(1, p); free(a);
    puts("Rest ends with a signal, sidechain, MIDI, parameter, bypass, editor, own sound, reset or crash");
}

int main(void) {
    // Non-finite sidechain samples must not reach the plugin (they would poison its state);
    // the main input has always been sanitised the same way.
    VMWorkerProxy* p = open_proxy(64);
    float audio[128], side[128];
    for (int block = 0; block < 3; ++block) {
        for (int i = 0; i < 128; ++i) { audio[i] = 1; side[i] = i % 3 == 0 ? NAN : i % 3 == 1 ? INFINITY : .25f; }
        vmw_process(p, audio, side, 64);
        render(p);
    }
    for (int i = 0; i < 128; ++i) assert(lastSide[i] == (i % 3 == 2 ? .25f : 0));
    assert(audio[0] == .5f);
    close_proxy(p);
    puts("Non-finite sidechain input is replaced with silence before the worker");

    // Block-wise transport against the frame-by-frame original: bit-exact output, parts
    // and transport state across block sizes that straddle quanta, lateness, faults,
    // resync/reset, latency changes (including the largest), NaNs and parts on/off.
    compare_with_reference(64, 300, 20000, 0);
    compare_with_reference(256, 1024, 8000, 0);
    compare_with_reference(512, 512, 4000, 1);
    compare_with_reference(4096, 9000, 300, 1);
    compare_with_reference(1, 7, 20000, 0);
    puts("Block-wise transport matches the frame-by-frame reference bit for bit");

    rest_in_silence();

    // Transport cost with para-out parts, for the record.
    p = open_proxy(512);
    float big[1024], parts[VMW_MAX_PARTS*1024];
    mach_timebase_info_data_t base; mach_timebase_info(&base);
    // Best of 20 rounds of 100 blocks: on a busy machine a mean mostly measures preemption.
    for (int withParts = 0; withParts < 2; ++withParts) {
        double best = 1e9; const int blocks = 100;
        for (int round = 0; round < 20; ++round) {
            uint64_t total = 0;
            for (int block = 0; block < blocks; ++block) {
                for (int i = 0; i < 1024; ++i) big[i] = (float)((block + i) % 7) * .1f;
                uint64_t begin = mach_absolute_time();
                vmw_process_parts(p, big, big, withParts ? parts : NULL, 512);
                total += mach_absolute_time() - begin;
                render(p);
            }
            double us = (double)total*base.numer/base.denom/1000.0/blocks;
            if (us < best) best = us;
        }
        printf("Bridge transport: %.2f us per 512-frame block %s parts (best of 20 rounds)\n", best, withParts ? "with" : "without");
    }
    close_proxy(p);
    return 0;
}
