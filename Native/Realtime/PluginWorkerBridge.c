#include "VMNative.h"
#include "VMWorkerProtocol.h"
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <semaphore.h>
#include <stdatomic.h>
#include <math.h>
#include <mach/mach_time.h>
#include <os/os_sync_wait_on_address.h>

typedef struct {
    VMWorkerShared* shared;
    sem_t* wake;
    int fd;
    uint32_t quantum, offset, wet, fault, misses, missLimit;
    // Blocks during which a missed deadline is counted but cannot fault (host-local).
    uint32_t grace;
    uint32_t synchronous, starved; // starved: late blocks in a row, whatever the reason
    double rate;
    uint64_t quiet;    // Frames of silence, in and out, up to now.
    uint32_t skipped;  // The last quantum was kept from the resting worker.
    uint32_t resting, bypassSeen;
    uint64_t sequence, dryPosition;
    float input[VMW_FRAMES*2], side[VMW_FRAMES*2], output[VMW_FRAMES*2];
    // Para-out parts, read out in step with `output`. Heap, not inline: four
    // stereo blocks would otherwise double the size of every proxy.
    float* partOutput;
    float* dry;
    _Atomic uint64_t late;
} VMWorkerProxy;
void* vmw_open(const char* path, const char* semaphore, int quantum, double rate) {
    if (quantum < 1 || quantum > VMW_FRAMES) return NULL;
    VMWorkerProxy* p = calloc(1, sizeof(*p)); if (!p) return NULL;
    p->fd = open(path, O_RDWR|O_CREAT|O_EXCL, 0600);
    if (p->fd < 0 || ftruncate(p->fd, sizeof(VMWorkerShared))) { if (p->fd>=0) close(p->fd); free(p); return NULL; }
    p->shared = mmap(NULL, sizeof(VMWorkerShared), PROT_READ|PROT_WRITE, MAP_SHARED, p->fd, 0);
    if (p->shared == MAP_FAILED) { close(p->fd); free(p); return NULL; }
    memset(p->shared,0,sizeof(VMWorkerShared));
    p->shared->magic=VMW_MAGIC; p->shared->quantum=quantum;
    (void)mlock(p->shared,sizeof(VMWorkerShared));
    p->wake=sem_open(semaphore,O_CREAT|O_EXCL,0600,0);
    if (p->wake==SEM_FAILED) { munmap(p->shared,sizeof(VMWorkerShared)); close(p->fd); free(p); return NULL; }
    p->quantum=quantum; p->rate=rate; p->missLimit=(uint32_t)fmax(8,ceil(rate*.25/quantum));
    p->dry=calloc((VMW_MAX_LATENCY+VMW_FRAMES+1)*2,sizeof(float));
    p->partOutput=calloc((size_t)VMW_MAX_PARTS*VMW_FRAMES*2,sizeof(float));
    if (!p->dry||!p->partOutput) { sem_close(p->wake); munmap(p->shared,sizeof(VMWorkerShared));close(p->fd);free(p->dry);free(p->partOutput);free(p);return NULL; }
    return p;
}
void vmw_close(void* handle) {
    VMWorkerProxy* p=handle; if(!p)return;
    sem_close(p->wake); munlock(p->shared,sizeof(VMWorkerShared));munmap(p->shared,sizeof(VMWorkerShared));close(p->fd);free(p->dry);free(p->partOutput);free(p);
}
int vmw_ready(void* handle) { VMWorkerProxy* p=handle;return p ? (int)__atomic_load_n(&p->shared->ready,__ATOMIC_ACQUIRE) : 2; }
int vmw_fault(void* handle) { VMWorkerProxy* p=handle;return p ? (int)__atomic_load_n(&p->fault,__ATOMIC_ACQUIRE) : 1; }
void vmw_set_fault(void* handle,int fault) { VMWorkerProxy* p=handle;if(p)__atomic_store_n(&p->fault,(uint32_t)fault,__ATOMIC_RELEASE); }
int vmw_latency(void* handle) { VMWorkerProxy* p=handle;return p ? (p->synchronous?0:(int)p->quantum)+(int)__atomic_load_n(&p->shared->latency,__ATOMIC_ACQUIRE) : 0; }
int vmw_side_channels(void* handle) { VMWorkerProxy* p=handle;return p ? (int)__atomic_load_n(&p->shared->sideChannels,__ATOMIC_ACQUIRE) : 0; }
uint64_t vmw_late(void* handle) { VMWorkerProxy* p=handle;return p ? atomic_load(&p->late) : 0; }
uint64_t vmw_editor(void* handle) { VMWorkerProxy* p=handle;return p ? __atomic_add_fetch(&p->shared->editorCommand,1,__ATOMIC_RELEASE) : 0; }
uint64_t vmw_editor_ack(void* handle) { VMWorkerProxy* p=handle;return p ? __atomic_load_n(&p->shared->editorAck,__ATOMIC_ACQUIRE) : 0; }
uint64_t vmw_snapshot(void* handle) { VMWorkerProxy* p=handle;return p ? __atomic_add_fetch(&p->shared->snapshotCommand,1,__ATOMIC_RELEASE) : 0; }
void vmw_plugin_reset(void* handle) { VMWorkerProxy* p=handle;if(p)__atomic_add_fetch(&p->shared->resetCommand,1,__ATOMIC_RELEASE); }
uint64_t vmw_snapshot_ack(void* handle) { VMWorkerProxy* p=handle;return p ? __atomic_load_n(&p->shared->snapshotAck,__ATOMIC_ACQUIRE) : 0; }
static double restSeconds; // Atomic.
void vmw_set_rest_seconds(double seconds) { double value=seconds>0?seconds:0;__atomic_store(&restSeconds,&value,__ATOMIC_RELAXED); }
int vmw_resting(void* handle) { VMWorkerProxy* p=handle;return p?(int)__atomic_load_n(&p->resting,__ATOMIC_RELAXED):0; }
static inline int vmw_exceeds(const float* samples,size_t count,float limit) {
    int loud=0;
    for(size_t i=0;i<count;++i) loud|=(samples[i]>limit)|(samples[i]<-limit);
    return loud;
}
// Whether the quantum just collected can be kept from the worker. Its output is known then:
// silence went in, and nothing has come out for longer than the plugin says it sounds.
static int vmw_rests(VMWorkerProxy* p) {
    double seconds;__atomic_load(&restSeconds,&seconds,__ATOMIC_RELAXED);
    const uint32_t tail=__atomic_load_n(&p->shared->tailFrames,__ATOMIC_ACQUIRE);
    const uint32_t bypass=__atomic_load_n(&p->shared->bypass,__ATOMIC_ACQUIRE);
    const int changed=bypass!=p->bypassSeen;p->bypassSeen=bypass;
    if(seconds<=0||tail==UINT32_MAX||changed||vmw_ready(p)!=1||vmw_fault(p)
       ||__atomic_load_n(&p->shared->editorVisible,__ATOMIC_ACQUIRE)
       ||__atomic_load_n(&p->shared->midiWrite,__ATOMIC_ACQUIRE)!=__atomic_load_n(&p->shared->midiRead,__ATOMIC_ACQUIRE)
       ||__atomic_load_n(&p->shared->parameterWrite,__ATOMIC_ACQUIRE)!=__atomic_load_n(&p->shared->parameterRead,__ATOMIC_ACQUIRE)
       ||vmw_exceeds(p->input,(size_t)p->quantum*2,1e-7f)||vmw_exceeds(p->side,(size_t)p->quantum*2,1e-7f)) p->quiet=0;
    else p->quiet+=p->quantum;
    const int resting=(double)p->quiet>seconds*p->rate+(double)tail+(double)__atomic_load_n(&p->shared->latency,__ATOMIC_ACQUIRE);
    __atomic_store_n(&p->resting,(uint32_t)resting,__ATOMIC_RELAXED);
    // One block a second still goes through: it keeps the worker's memory and the plugin's
    // own clock alive, and shows whether the plugin has started to sound by itself.
    const uint64_t interval=(uint64_t)fmax(1,p->rate/p->quantum);
    return resting&&p->sequence%interval!=0;
}
static void vmw_restart(VMWorkerProxy* p,uint64_t clearFrames) {
    const uint64_t dryCapacity=VMW_MAX_LATENCY+VMW_FRAMES+1;
    if(clearFrames>dryCapacity)clearFrames=dryCapacity;
    p->sequence=((p->sequence+VMW_PACKETS-1)/VMW_PACKETS)*VMW_PACKETS+VMW_PACKETS;
    p->offset=0;p->wet=0;p->dryPosition=0;p->misses=0;p->quiet=0;p->skipped=0;__atomic_store_n(&p->resting,0,__ATOMIC_RELAXED);__atomic_store_n(&p->starved,0,__ATOMIC_RELAXED);
    // After restart the first `delay` reads come from the end of the dry ring.
    memset(p->dry+(dryCapacity-clearFrames)*2,0,clearFrames*2*sizeof(float));
    for(int i=0;i<VMW_PACKETS;++i) {
        uint32_t state=__atomic_load_n(&p->shared->packets[i].state,__ATOMIC_ACQUIRE);
        if(state==1||state==3)__atomic_compare_exchange_n(&p->shared->packets[i].state,&state,0,0,__ATOMIC_ACQ_REL,__ATOMIC_ACQUIRE);
    }
}
// After a stream restart (wake, engine rebuild) a heavy plugin can take a few seconds
// to catch up, which would otherwise exceed missLimit and get a healthy worker killed.
// Call with IO stopped; vmw_reset keeps it. Misses during the grace are still counted.
void vmw_arm_grace(void* handle,double seconds) {
    VMWorkerProxy* p=handle;if(!p||seconds<=0)return;
    p->grace=(uint32_t)fmin(1e6,ceil(seconds*4.0)*p->missLimit);
}
void vmw_reset(void* handle) {
    VMWorkerProxy* p=handle;if(!p)return;
    vmw_restart(p,VMW_MAX_LATENCY+VMW_FRAMES+1);
}
// Render-thread variant: clears only the dry span that can be read before it is rewritten.
void vmw_resync(void* handle) {
    VMWorkerProxy* p=handle;if(!p)return;
    uint32_t intrinsic=__atomic_load_n(&p->shared->latency,__ATOMIC_ACQUIRE);
    if(intrinsic>VMW_MAX_LATENCY)intrinsic=VMW_MAX_LATENCY;
    vmw_restart(p,(uint64_t)p->quantum+intrinsic);
}
// Copies `count` samples, replacing NaN/Inf with silence. Vectorises.
static inline void vmw_copy_finite(float* restrict target,const float* restrict source,size_t count) {
    for(size_t i=0;i<count;++i) { float value=source[i]; target[i]=isfinite(value)?value:0; }
}
// Nonblocking RT transport. Late/crashed workers produce a latency-matched dry signal.
// `parts`, when given, receives the plugin's para-out buses for this block:
// `VMW_MAX_PARTS` stereo blocks of `frames`, one after another. They are silent
// whenever the dry path is in use (late worker, fault, not ready), because a
// part has no dry equivalent to fall back to.
//
// Works in runs of frames that stay inside one quantum and do not wrap the dry ring, so
// the per-frame work is plain copies. Within a run the delayed dry samples are read
// before the run's input is stored: that matches frame-by-frame order exactly because
// the delay (quantum + plugin latency) is at least the run length, and runs are also
// kept no longer than `dryCapacity - delay`, so a read never lands on a slot this run
// is about to overwrite.
void vmw_process_parts(void* handle,float* audio,const float* side,float* parts,int frames) {
    VMWorkerProxy* p=handle;
    if(!p||frames<=0) { if(parts&&frames>0) memset(parts,0,(size_t)VMW_MAX_PARTS*(size_t)frames*2*sizeof(float)); return; }
    const uint64_t dryCapacity=VMW_MAX_LATENCY+VMW_FRAMES+1;
    uint32_t intrinsic=__atomic_load_n(&p->shared->latency,__ATOMIC_ACQUIRE);
    if(intrinsic>VMW_MAX_LATENCY) { vmw_set_fault(p,4);intrinsic=VMW_MAX_LATENCY; }
    const uint64_t delay=p->quantum+intrinsic;
    int frame=0;
    while(frame<frames) {
        if(p->offset==0) {
            p->wet=0;
            if(p->dryPosition>=p->quantum) {
                uint64_t expected=p->sequence-1;
                VMWorkerPacket* packet=&p->shared->packets[expected%VMW_PACKETS];
                if(p->skipped&&!vmw_fault(p)) {
                    memset(p->output,0,p->quantum*2*sizeof(float));
                    if(parts) memset(p->partOutput,0,(size_t)VMW_MAX_PARTS*p->quantum*2*sizeof(float));
                    p->wet=1;p->misses=0;
                } else if(!vmw_fault(p)&&__atomic_load_n(&packet->state,__ATOMIC_ACQUIRE)==3&&packet->sequence==expected) {
                    memcpy(p->output,packet->output,p->quantum*2*sizeof(float));
                    if(parts) memcpy(p->partOutput,packet->parts,(size_t)VMW_MAX_PARTS*p->quantum*2*sizeof(float));
                    __atomic_store_n(&packet->state,0,__ATOMIC_RELEASE);p->wet=1;p->misses=0;
                    if(p->quiet&&(vmw_exceeds(p->output,(size_t)p->quantum*2,1e-6f)
                       ||(parts&&vmw_exceeds(p->partOutput,(size_t)vmw_part_count(p)*p->quantum*2,1e-6f)))) p->quiet=0;
                } else if(vmw_ready(p)==1&&!vmw_fault(p)) {
                    atomic_fetch_add(&p->late,1);
                    if(!p->grace&&++p->misses>=p->missLimit) vmw_set_fault(p,3);
                }
                if(p->grace) --p->grace;
            }
        }
        const uint64_t writeAt=p->dryPosition%dryCapacity;
        const uint64_t readAt=(p->dryPosition+dryCapacity-delay)%dryCapacity;
        uint64_t run=(uint64_t)(frames-frame);
        if(run>p->quantum-p->offset) run=p->quantum-p->offset;
        if(run>dryCapacity-writeAt) run=dryCapacity-writeAt;
        if(run>dryCapacity-readAt) run=dryCapacity-readAt;
        if(run>dryCapacity-delay) run=dryCapacity-delay;
        const size_t samples=(size_t)run*2, o=(size_t)p->offset*2;
        float* chunk=audio+(size_t)frame*2;
        vmw_copy_finite(p->input+o,chunk,samples);
        // Sanitised like the main input: a NaN would poison the plugin's filters for good.
        if(side) vmw_copy_finite(p->side+o,side+(size_t)frame*2,samples);
        else memset(p->side+o,0,samples*sizeof(float));
        vmw_copy_finite(chunk,p->wet?p->output+o:p->dry+readAt*2,samples);
        memcpy(p->dry+writeAt*2,p->input+o,samples*sizeof(float));
        if(parts) {
            for(int part=0;part<VMW_MAX_PARTS;++part) {
                float* target=parts+((size_t)part*(size_t)frames+(size_t)frame)*2;
                // Stride is the quantum, not VMW_FRAMES: that is how the worker packs
                // the packet, and reading it as if the blocks were full-size
                // put every part after the first in the wrong place.
                if(p->wet) vmw_copy_finite(target,p->partOutput+(size_t)part*p->quantum*2+o,samples);
                else memset(target,0,samples*sizeof(float));
            }
        }
        p->dryPosition+=run; p->offset+=(uint32_t)run; frame+=(int)run;
        if(p->offset==p->quantum) {
            p->skipped=(uint32_t)vmw_rests(p);
            VMWorkerPacket* packet=&p->shared->packets[p->sequence%VMW_PACKETS];
            uint32_t state=__atomic_load_n(&packet->state,__ATOMIC_ACQUIRE);
            if(state==3) { __atomic_store_n(&packet->state,0,__ATOMIC_RELEASE);state=0; }
            if(!p->skipped&&state==0&&vmw_ready(p)==1&&!vmw_fault(p)) {
                packet->sequence=p->sequence;packet->frames=p->quantum;
                memcpy(packet->input,p->input,p->quantum*2*sizeof(float));
                memcpy(packet->side,p->side,p->quantum*2*sizeof(float));
                __atomic_store_n(&packet->state,1,__ATOMIC_RELEASE);sem_post(p->wake);
            }
            ++p->sequence;p->offset=0;
        }
    }
}
int vmw_synchronous_available(void) { if(__builtin_available(macOS 14.4,*)) return 1; return 0; }
void vmw_set_synchronous(void* handle,int enabled) {
    VMWorkerProxy* p=handle;if(!p)return;
    p->synchronous=enabled&&vmw_synchronous_available();
    __atomic_store_n(&p->shared->synchronous,p->synchronous,__ATOMIC_RELEASE);
}
int vmw_starving(void* handle) { VMWorkerProxy* p=handle;return p&&__atomic_load_n(&p->starved,__ATOMIC_RELAXED)>=p->missLimit; }
// Sleeps until the worker marks the packet complete. The kernel compares the value before
// it sleeps, so a packet that completes in between is never missed.
static int vmw_await(uint32_t* state,uint64_t deadline) {
    for(;;) {
        const uint32_t seen=__atomic_load_n(state,__ATOMIC_ACQUIRE);
        if(seen==3) return 1;
        if(mach_absolute_time()>=deadline) return 0;
        if(__builtin_available(macOS 14.4,*))
            os_sync_wait_on_address_with_deadline(state,seen,sizeof(*state),OS_SYNC_WAIT_ON_ADDRESS_SHARED,OS_CLOCK_MACH_ABSOLUTE_TIME,deadline);
        else return 0;
    }
}
// Submits each block and waits for it, so only the plugin's own latency remains. A result
// that misses the deadline costs one dry block; the worker still renders it, which keeps the
// plugin's history complete. The deadline is shared by all inserts of a callback, so one
// that hangs cannot take the whole mix down with it.
void vmw_process_synchronous(void* handle,float* audio,const float* side,float* parts,int frames,uint64_t deadline) {
    VMWorkerProxy* p=handle;
    if(!p||frames<=0) { if(parts&&frames>0) memset(parts,0,(size_t)VMW_MAX_PARTS*(size_t)frames*2*sizeof(float)); return; }
    const uint64_t dryCapacity=VMW_MAX_LATENCY+VMW_FRAMES+1;
    uint32_t delay=__atomic_load_n(&p->shared->latency,__ATOMIC_ACQUIRE);
    if(delay>VMW_MAX_LATENCY) { vmw_set_fault(p,4);delay=VMW_MAX_LATENCY; }
    int count;
    for(int frame=0;frame<frames;frame+=count) {
        count=frames-frame; if(count>(int)p->quantum) count=(int)p->quantum;
        const size_t samples=(size_t)count*2;
        float* chunk=audio+(size_t)frame*2;
        vmw_copy_finite(p->input,chunk,samples);
        VMWorkerPacket* packet=&p->shared->packets[p->sequence%VMW_PACKETS];
        int wet=0;
        if(vmw_ready(p)==1&&!vmw_fault(p)) {
            uint32_t state=__atomic_load_n(&packet->state,__ATOMIC_ACQUIRE);
            if(state==3) { __atomic_store_n(&packet->state,0,__ATOMIC_RELEASE);state=0; }
            const int inTime=mach_absolute_time()<deadline;
            if(state==0) {
                packet->sequence=p->sequence;packet->frames=(uint32_t)count;
                memcpy(packet->input,p->input,samples*sizeof(float));
                // Sanitised like the main input: a NaN would poison the plugin's filters for good.
                if(side) vmw_copy_finite(packet->side,side+(size_t)frame*2,samples);
                else memset(packet->side,0,samples*sizeof(float));
                __atomic_store_n(&packet->state,1,__ATOMIC_RELEASE);sem_post(p->wake);
                wet=vmw_await(&packet->state,deadline);
            }
            if(wet) { p->misses=0;__atomic_store_n(&p->starved,0,__ATOMIC_RELAXED); }
            else {
                atomic_fetch_add(&p->late,1);
                __atomic_store_n(&p->starved,p->starved+1,__ATOMIC_RELAXED);
                // Only a worker that was given time is to blame; another insert may have used it up.
                if(!p->grace&&inTime&&++p->misses>=p->missLimit) vmw_set_fault(p,3);
            }
            if(p->grace) --p->grace;
        }
        // The input is stored before the delayed dry signal is read: the delay may be zero.
        for(int i=0;i<count;++i) {
            const uint64_t at=(p->dryPosition+(uint64_t)i)%dryCapacity;
            p->dry[at*2]=p->input[i*2];p->dry[at*2+1]=p->input[i*2+1];
        }
        if(wet) vmw_copy_finite(chunk,packet->output,samples);
        else for(int i=0;i<count;++i) {
            const uint64_t at=(p->dryPosition+(uint64_t)i+dryCapacity-delay)%dryCapacity;
            chunk[i*2]=p->dry[at*2];chunk[i*2+1]=p->dry[at*2+1];
        }
        if(parts) for(int part=0;part<VMW_MAX_PARTS;++part) {
            float* target=parts+((size_t)part*(size_t)frames+(size_t)frame)*2;
            if(wet) vmw_copy_finite(target,packet->parts+(size_t)part*samples,samples);
            else memset(target,0,samples*sizeof(float));
        }
        if(wet) __atomic_store_n(&packet->state,0,__ATOMIC_RELEASE);
        p->dryPosition+=(uint64_t)count;++p->sequence;
    }
}
void vmw_process(void* handle,float* audio,const float* side,int frames) {
    vmw_process_parts(handle,audio,side,NULL,frames);
}
int vmw_part_count(void* handle) {
    VMWorkerProxy* p=handle;
    if(!p) return 0;
    uint32_t count=__atomic_load_n(&p->shared->partCount,__ATOMIC_ACQUIRE);
    return count>VMW_MAX_PARTS?VMW_MAX_PARTS:(int)count;
}
void vmw_part_name(void* handle,int index,char* out,int size) {
    if(!out||size<=0) return;
    out[0]=0;
    VMWorkerProxy* p=handle;
    if(!p||index<0||index>=VMW_MAX_PARTS) return;
    strncpy(out,p->shared->partNames[index],(size_t)size-1); out[size-1]=0;
}

void vmw_seed_latency(void* handle,int latency) { VMWorkerProxy* p=handle;if(p)__atomic_store_n(&p->shared->latency,(uint32_t)fmax(0,fmin(VMW_MAX_LATENCY,latency)),__ATOMIC_RELEASE); }

// Soft bypass keeps the worker running so latency and plugin state stay continuous.
void vmw_set_soft_bypass(void* handle,int enabled) { VMWorkerProxy* p=handle;if(p)__atomic_store_n(&p->shared->bypass,(uint32_t)(enabled?1:0),__ATOMIC_RELEASE); }
int vmw_has_bypass_parameter(void* handle) { VMWorkerProxy* p=handle;return p ? (int)__atomic_load_n(&p->shared->hasBypassParameter,__ATOMIC_ACQUIRE) : 0; }
uint32_t vmw_render_micros(void* handle) { VMWorkerProxy* p=handle;return p ? __atomic_load_n(&p->shared->renderMicros,__ATOMIC_ACQUIRE) : 0; }
uint32_t vmw_touched(void* handle,uint32_t* serial) {
    VMWorkerProxy* p=handle;if(!p){ if(serial)*serial=0; return 0; }
    if(serial)*serial=__atomic_load_n(&p->shared->touchedSerial,__ATOMIC_ACQUIRE);
    return __atomic_load_n(&p->shared->touchedParameter,__ATOMIC_ACQUIRE);
}
// Single producer (the CoreMIDI input thread). Returns 0 when the ring is full.
int vmw_midi_push(void* handle,uint32_t message) {
    VMWorkerProxy* p=handle;if(!p||__atomic_load_n(&p->shared->ready,__ATOMIC_ACQUIRE)!=1)return 0;
    uint32_t write=__atomic_load_n(&p->shared->midiWrite,__ATOMIC_RELAXED);
    uint32_t read=__atomic_load_n(&p->shared->midiRead,__ATOMIC_ACQUIRE);
    if(write-read>=VMW_MIDI_EVENTS)return 0;
    p->shared->midi[write%VMW_MIDI_EVENTS]=message;
    __atomic_store_n(&p->shared->midiWrite,write+1,__ATOMIC_RELEASE);
    return 1;
}
// Single producer (the host main thread). Returns 0 when the ring is full.
int vmw_parameter_push(void* handle,uint32_t index,float value) {
    VMWorkerProxy* p=handle;if(!p||!isfinite(value))return 0;
    uint32_t write=__atomic_load_n(&p->shared->parameterWrite,__ATOMIC_RELAXED);
    uint32_t read=__atomic_load_n(&p->shared->parameterRead,__ATOMIC_ACQUIRE);
    if(write-read>=VMW_PARAM_EVENTS)return 0;
    VMWorkerParameter* slot=&p->shared->parameters[write%VMW_PARAM_EVENTS];
    slot->index=index; slot->value=value<0?0:value>1?1:value;
    __atomic_store_n(&p->shared->parameterWrite,write+1,__ATOMIC_RELEASE);
    return 1;
}
