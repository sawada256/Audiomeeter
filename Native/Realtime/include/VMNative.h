#pragma once
#include <stdint.h>
#include "VMWorkerProtocol.h"
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
void* vm_counter_create(void);
void vm_counter_destroy(void* counter);
uint64_t vm_counter_load(void* counter);
void vm_counter_store(void* counter, uint64_t value);
int vm_host_load(const char* path);
void* vm_plugin_create(const char* path, double rate, int block, char* error, int errorSize);
const char* vm_plugin_scan(const char* path);
void* vm_plugin_create_named(const char* path, const char* identifier, double rate, int block, char* error, int errorSize);
void vm_plugin_destroy(void* plugin);
void vm_plugin_prepare(void* plugin, double rate, int block);
void vm_plugin_process(void* plugin, float* interleaved, int frames);
int vm_plugin_latency(void* plugin);
void vm_plugin_editor(void* plugin);
const char* vm_plugin_name(void* plugin);
const char* vm_plugin_state(void* plugin);
void vm_plugin_restore(void* plugin, const char* state);
#ifdef __cplusplus
}
#endif
// Wire format shared with the HAL driver's vmcl/vmtr properties.
typedef struct { int32_t pid; float gain; } VMAppClient;
#ifdef __cplusplus
extern "C" {
#endif
void* vmw_open(const char* path,const char* semaphore,int quantum,double rate);
// Synchronous transport: the caller waits for the worker inside the same block, so the
// transport adds no delay. Needs macOS 14.4 (vmw_synchronous_available). Change the mode
// only while nothing is processing, and call vmw_reset afterwards.
int vmw_synchronous_available(void);
void vmw_set_synchronous(void* handle,int enabled);
// Like vmw_process_parts (`parts` may be NULL); gives up waiting at `deadline`
// (mach_absolute_time) and passes the dry signal on for that block.
void vmw_process_synchronous(void* handle,float* audio,const float* side,float* parts,int frames,uint64_t deadline);
// 1 while the results have been too late for about a quarter of a second in a row.
int vmw_starving(void* handle);
// Lets plugins rest in silence, for all workers: once input and output have been silent for
// `seconds` plus the plugin's own tail, only about one block a second is handed to the worker.
// A signal, MIDI, a parameter or an open plugin window ends the rest with that very block.
// 0 turns it off. Not used by the synchronous transport.
void vmw_set_rest_seconds(double seconds);
int vmw_resting(void* handle);
void vmw_close(void* handle);
int vmw_ready(void* handle);
int vmw_fault(void* handle);
void vmw_set_fault(void* handle,int fault);
int vmw_latency(void* handle);
int vmw_side_channels(void* handle);
uint64_t vmw_late(void* handle);
uint64_t vmw_editor(void* handle);
uint64_t vmw_editor_ack(void* handle);
uint64_t vmw_snapshot(void* handle);
uint64_t vmw_snapshot_ack(void* handle);
void vmw_plugin_reset(void* handle);
void vmw_seed_latency(void*, int);
void vmw_reset(void* handle);
void vmw_arm_grace(void* handle,double seconds);
void vmw_resync(void* handle);
void vmw_set_soft_bypass(void* handle,int enabled);
int vmw_has_bypass_parameter(void* handle);
uint32_t vmw_render_micros(void* handle);
uint32_t vmw_touched(void* handle,uint32_t* serial);
int vmw_midi_push(void* handle,uint32_t message);
int vmw_parameter_push(void* handle,uint32_t index,float value);
void vmw_process(void* handle,float* audio,const float* side,int frames);
// Para-out: `parts` receives VMW_MAX_PARTS stereo blocks of `frames`, back to
// back, of which vmw_part_count() carry audio. Silent while the dry path is in
// use, since a part has nothing dry to fall back to.
void vmw_process_parts(void* handle,float* audio,const float* side,float* parts,int frames);
int vmw_part_count(void* handle);
void vmw_part_name(void* handle,int index,char* out,int size);
#ifdef __cplusplus
}
#endif
