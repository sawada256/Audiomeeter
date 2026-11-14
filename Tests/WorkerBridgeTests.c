// Host-side worker transport (PluginWorkerBridge.c) against an in-process fake worker,
// so packet handling is deterministic: the test "renders" submitted packets itself.
#include "../Native/Realtime/PluginWorkerBridge.c"
#include <assert.h>
#include <stdio.h>
#include <mach/mach_time.h>

static char path[512], semaphore[64];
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
static VMWorkerProxy* open_proxy(int quantum) {
    snprintf(path, sizeof path, "%s/vmw-bridge-test-%d", getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp", (int)getpid());
    snprintf(semaphore, sizeof semaphore, "/vmw-bt-%d", (int)getpid());
    unlink(path); sem_unlink(semaphore);
    VMWorkerProxy* p = vmw_open(path, semaphore, quantum, 48000);
    assert(p);
    __atomic_store_n(&p->shared->ready, 1, __ATOMIC_RELEASE);
    return p;
}
static void close_proxy(VMWorkerProxy* p) { vmw_close(p); unlink(path); sem_unlink(semaphore); }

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

    // Transport cost with para-out parts, for the record.
    p = open_proxy(512);
    float big[1024], parts[VMW_MAX_PARTS*1024];
    mach_timebase_info_data_t base; mach_timebase_info(&base);
    for (int withParts = 0; withParts < 2; ++withParts) {
        uint64_t total = 0; const int blocks = 2000;
        for (int block = 0; block < blocks; ++block) {
            for (int i = 0; i < 1024; ++i) big[i] = (float)((block + i) % 7) * .1f;
            uint64_t begin = mach_absolute_time();
            vmw_process_parts(p, big, big, withParts ? parts : NULL, 512);
            total += mach_absolute_time() - begin;
            render(p);
        }
        printf("Bridge transport: %.2f us per 512-frame block %s parts\n", (double)total*base.numer/base.denom/1000.0/blocks, withParts ? "with" : "without");
    }
    close_proxy(p);
    return 0;
}
