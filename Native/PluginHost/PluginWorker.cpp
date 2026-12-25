#include <juce_audio_utils/juce_audio_utils.h>
#include "../Realtime/include/VMWorkerProtocol.h"
#include <fcntl.h>
#include <sys/mman.h>
#include <semaphore.h>
#include <unistd.h>
#include <atomic>
#include <cerrno>
#include <sys/event.h>
#include <pthread.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <thread>
#include <os/os_sync_wait_on_address.h>
using namespace juce;
extern "C" {
void* vm_juce_create_named(const char*,const char*,double,int,char*,int);
void vm_juce_destroy(void*);
void vm_juce_process_side(void*,float*,const float*,int);
void vm_juce_editor(void*);
void vm_juce_hide_editor(void*);
void vm_juce_release_hidden_editor(void*);
void vm_return_focus_to_parent(int);
void vm_configure_worker_application(void);
void vm_stay_accessory(void);
int vm_quitting_for_logout(void);
const char* vm_juce_identifier(void*);
const char* vm_juce_scan(const char*);
const char* vm_juce_scan_error();
const char* vm_juce_name(void*);
const char* vm_juce_state(void*);
void vm_juce_restore(void*,const char*);
int vm_juce_latency(void*);
uint32_t vm_juce_tail(void*);
int vm_juce_side_channels(void*);
int vm_juce_editor_visible(void*);
void vm_juce_process_ex(void*,float*,const float*,int,const uint32_t*,int,int,float*,int);
int vm_juce_part_count(void*);
void vm_juce_part_name(void*,int,char*,int);
int vm_juce_has_bypass(void*);
void vm_juce_set_parameter(void*,int,float);
const char* vm_juce_parameters(void*);
void vm_juce_set_touch_callback(void*,void(*)(void*,int),void*);
void vm_juce_reset(void*);
}
class PluginWorker final : public JUCEApplication, private Timer {
    void* plugin=nullptr;
    VMWorkerShared* shared=nullptr;
    sem_t* wake=SEM_FAILED;
    int fd=-1;
    File metadata, parameterList;
    uint32_t midiScratch[VMW_MIDI_EVENTS];
    std::thread audio;
    std::atomic<bool> quitting{false};
    uint64_t editorSeen=0, snapshotSeen=0, resetSeen=0;
    int snapshots=0;
    double rate=48000;
    bool editorWasVisible=false, openingEditor=false;
    // Timer ticks the editor has been hidden. It is freed only after a few, so a window
    // hidden while the plugin is still handling the close is not deleted under it.
    static constexpr int editorReleaseTicks=3;
    int editorHiddenTicks=0;
    int tailTicks=0;
    int accessoryTicks=0;
    // Plugin DSP runs against the mixer's block deadline, so schedule it like an
    // audio IO thread. The kernel demotes it if it exceeds the declared budget.
    static void makeRealtime(double sampleRate,uint32_t quantum) {
        mach_timebase_info_data_t base; if(mach_timebase_info(&base)!=KERN_SUCCESS||base.numer==0)return;
        const double ticksPerNs=(double)base.denom/base.numer;
        const double periodNs=quantum/jmax(8000.0,sampleRate)*1.0e9;
        thread_time_constraint_policy_data_t policy;
        policy.period=(uint32_t)(periodNs*ticksPerNs);
        policy.computation=(uint32_t)(jlimit(50000.0,20000000.0,periodNs*0.5)*ticksPerNs);
        policy.constraint=(uint32_t)(jmax(periodNs*0.9,jlimit(50000.0,20000000.0,periodNs*0.5))*ticksPerNs);
        policy.preemptible=1;
        thread_policy_set(pthread_mach_thread_np(pthread_self()),THREAD_TIME_CONSTRAINT_POLICY,(thread_policy_t)&policy,THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
public:
    const String getApplicationName() override { return "AM Plugin Worker"; }
    const String getApplicationVersion() override { return "1.2.2"; }
    bool moreThanOneInstanceAllowed() override { return true; }
    static void watchParent(int parent) {
        // Exit with the app. A parent that is already gone when the watch is registered
        // (ESRCH) or that we were reparented away from must also end the worker, and an
        // interrupted wait must not drop the watch: either left an orphan worker behind.
        if(parent>0) std::thread([parent] {
            int queue=kqueue(); struct kevent event;
            EV_SET(&event,parent,EVFILT_PROC,EV_ADD|EV_ENABLE,NOTE_EXIT,0,nullptr);
            if(queue<0) { if(getppid()!=parent) _exit(0); return; }
            if(kevent(queue,&event,1,nullptr,0,nullptr)!=0) {
                if(errno==ESRCH || getppid()!=parent) _exit(0);
                close(queue); return;
            }
            if(getppid()!=parent) _exit(0);
            for(;;) {
                const int fired=kevent(queue,nullptr,0,&event,1,nullptr);
                if(fired>0) _exit(0);
                if(fired<0 && errno!=EINTR) break;
            }
            close(queue);
        }).detach();
    }
    // --scan <plugin> <output>: lists the plugin's effects as {"entries":[...],"error":"..."}.
    // A process per plugin, so one that crashes or hangs costs only itself. Leaves without
    // unloading the plugin: the answer is complete, and some crash on the way out.
    static void scan(const String& path,const File& output) {
        auto* result=new DynamicObject();
        result->setProperty("entries",JSON::parse(String::fromUTF8(vm_juce_scan(path.toRawUTF8()))));
        result->setProperty("error",String::fromUTF8(vm_juce_scan_error()));
        _exit(output.replaceWithText(JSON::toString(var(result),true)) ? 0 : 1);
    }
    void initialise(const String&) override {
        const auto args=getCommandLineParameterArray();
        if(args.size()==3 && args[0]=="--scan") {
            vm_configure_worker_application();
            watchParent((int)getppid());
            MessageManager::callAsync([path=args[1],output=File(args[2])] { scan(path,output); });
            return;
        }
        if(args.size()!=1) { quit();return; }
        auto config=JSON::parse(File(args[0]));
        metadata=File(config["metadata"].toString());
        parameterList=metadata.getSiblingFile("parameters.json");
        vm_configure_worker_application();
        const int parent=(int)config["parentPID"];
        watchParent(parent);
        fd=open(config["shared"].toString().toRawUTF8(),O_RDWR);
        if(fd<0) { fail("ipc:");return; }
        shared=static_cast<VMWorkerShared*>(mmap(nullptr,sizeof(VMWorkerShared),PROT_READ|PROT_WRITE,MAP_SHARED,fd,0));
        if(shared==MAP_FAILED || shared->magic!=VMW_MAGIC || shared->quantum>VMW_FRAMES) { shared=nullptr;fail("ipc:");return; }
        wake=sem_open(config["semaphore"].toString().toRawUTF8(),0);
        if(wake==SEM_FAILED) { fail("ipc:");return; }
        // Load from the running event loop rather than before it starts: a plugin can show a
        // licence or error dialog while it loads, and that needs an application that has
        // finished launching.
        MessageManager::callAsync([this,config] { load(config); });
    }
    // Ends the worker with a reason the app can show: "<code>:<detail>" (see vm_juce_create_named).
    void fail(const String& error) {
        auto* result=new DynamicObject();result->setProperty("error",error);
        metadata.replaceWithText(JSON::toString(var(result)));
        if(shared) __atomic_store_n(&shared->ready,2,__ATOMIC_RELEASE);
        quit();
    }
    void load(const var& config) {
        char error[1024]={0};
        rate=(double)config["rate"];
        plugin=vm_juce_create_named(config["path"].toString().toRawUTF8(),config["identifier"].toString().toRawUTF8(),rate,shared->quantum,error,sizeof(error));
        if(!plugin) { fail(String::fromUTF8(error));return; }
        auto state=config["state"].toString();if(state.isNotEmpty())vm_juce_restore(plugin,state.toRawUTF8());
        int latency=vm_juce_latency(plugin);
        if(latency<0||latency>VMW_MAX_LATENCY) { fail("latency:"+String(latency));return; }
        __atomic_store_n(&shared->latency,(uint32_t)latency,__ATOMIC_RELEASE);
        __atomic_store_n(&shared->sideChannels,(uint32_t)vm_juce_side_channels(plugin),__ATOMIC_RELEASE);
        // Para-out parts, published once: the bus layout is fixed at load.
        const int parts=jlimit(0,(int)VMW_MAX_PARTS,vm_juce_part_count(plugin));
        for(int i=0;i<parts;++i) vm_juce_part_name(plugin,i,shared->partNames[i],VMW_PART_NAME);
        __atomic_store_n(&shared->partCount,(uint32_t)parts,__ATOMIC_RELEASE);
        __atomic_store_n(&shared->hasBypassParameter,(uint32_t)vm_juce_has_bypass(plugin),__ATOMIC_RELEASE);
        // Plugin-UI edits are reported so the host can offer "learn last touched parameter".
        vm_juce_set_touch_callback(plugin,[](void* context,int index) {
            auto* target=static_cast<VMWorkerShared*>(context);
            __atomic_store_n(&target->touchedParameter,(uint32_t)index,__ATOMIC_RELEASE);
            __atomic_add_fetch(&target->touchedSerial,1,__ATOMIC_RELEASE);
        },shared);
        parameterList.replaceWithText(String::fromUTF8(vm_juce_parameters(plugin)));
        __atomic_store_n(&shared->tailFrames,vm_juce_tail(plugin),__ATOMIC_RELEASE);
        // A restored state is not read back here. Some plugins apply it asynchronously and
        // still report their defaults now, which would replace the saved settings with them.
        saveState(state.isEmpty());
        audio=std::thread([this] { render(); });
        __atomic_store_n(&shared->ready,1,__ATOMIC_RELEASE);
        startTimer(100);
    }
    void render() {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        makeRealtime(rate,shared->quantum);
        mach_timebase_info_data_t base; mach_timebase_info(&base);
        resetSeen=__atomic_load_n(&shared->resetCommand,__ATOMIC_ACQUIRE);
        while(!quitting.load()) {
            if(sem_wait(wake)!=0)continue;
            if(quitting.load())break;
            VMWorkerPacket* next=nullptr;
            for(auto& packet:shared->packets) {
                if(__atomic_load_n(&packet.state,__ATOMIC_ACQUIRE)==1 && (!next||packet.sequence<next->sequence))next=&packet;
            }
            if(!next)continue;
            uint32_t submitted=1;
            if(!__atomic_compare_exchange_n(&next->state,&submitted,2,false,__ATOMIC_ACQ_REL,__ATOMIC_ACQUIRE))continue;
            // Host stream restarted (wake, engine rebuild): drop the plugin's buffered
            // history so it does not splice pre-gap audio onto the new stream.
            const uint64_t reset=__atomic_load_n(&shared->resetCommand,__ATOMIC_ACQUIRE);
            if(reset!=resetSeen) { resetSeen=reset; vm_juce_reset(plugin); }
            const int frames=jlimit(1,(int)shared->quantum,(int)next->frames);
            memcpy(next->output,next->input,(size_t)frames*2*sizeof(float));
            const uint64_t begin=mach_absolute_time();
            // Parameter changes from MIDI learn, applied before the block they affect.
            uint32_t write=__atomic_load_n(&shared->parameterWrite,__ATOMIC_ACQUIRE), read=__atomic_load_n(&shared->parameterRead,__ATOMIC_RELAXED);
            for(;read!=write;++read) { auto& change=shared->parameters[read%VMW_PARAM_EVENTS]; vm_juce_set_parameter(plugin,(int)change.index,change.value); }
            __atomic_store_n(&shared->parameterRead,read,__ATOMIC_RELEASE);
            int midiCount=0;
            write=__atomic_load_n(&shared->midiWrite,__ATOMIC_ACQUIRE); read=__atomic_load_n(&shared->midiRead,__ATOMIC_RELAXED);
            for(;read!=write&&midiCount<VMW_MIDI_EVENTS;++read) midiScratch[midiCount++]=shared->midi[read%VMW_MIDI_EVENTS];
            __atomic_store_n(&shared->midiRead,read,__ATOMIC_RELEASE);
            vm_juce_process_ex(plugin,next->output,next->side,frames,midiScratch,midiCount,(int)__atomic_load_n(&shared->bypass,__ATOMIC_ACQUIRE),
                               next->parts,(int)__atomic_load_n(&shared->partCount,__ATOMIC_ACQUIRE));
            __atomic_store_n(&shared->renderMicros,(uint32_t)((mach_absolute_time()-begin)*base.numer/jmax(1u,base.denom)/1000),__ATOMIC_RELEASE);
            int latency=vm_juce_latency(plugin);
            __atomic_store_n(&shared->latency,(uint32_t)jmax(0,latency),__ATOMIC_RELEASE);
            __atomic_store_n(&next->state,3,__ATOMIC_RELEASE);
            // The mixer's callback is waiting for this very packet.
            if(__atomic_load_n(&shared->synchronous,__ATOMIC_ACQUIRE)) {
                if(__builtin_available(macOS 14.4,*)) os_sync_wake_by_address_any(&next->state,sizeof(next->state),OS_SYNC_WAKE_BY_ADDRESS_SHARED);
            }
        }
    }
    // Last metadata written. While the editor is open the state is captured every 2 s;
    // rewriting an unchanged file cost a disk write here and a re-read and re-parse of
    // the whole (possibly large) state in the app, which reacts to the file's stamp.
    String savedMetadata;
    void saveState(bool withState=true) {
        auto* result=new DynamicObject();
        result->setProperty("name",String::fromUTF8(vm_juce_name(plugin)));
        result->setProperty("identifier",String::fromUTF8(vm_juce_identifier(plugin)));
        if(withState) result->setProperty("state",String::fromUTF8(vm_juce_state(plugin)));
        auto text=JSON::toString(var(result));
        if(text==savedMetadata && metadata.existsAsFile()) return;
        if(metadata.replaceWithText(text)) savedMetadata=std::move(text);
    }
    void timerCallback() override {
        // Plugins can change it at any time. Asking macOS is most of what an idle worker does, so
        // without an open window once a second is enough.
        if(editorWasVisible || ++accessoryTicks>=10) { accessoryTicks=0;vm_stay_accessory(); }
        auto editor=__atomic_load_n(&shared->editorCommand,__ATOMIC_ACQUIRE);
        // Creating an editor can take seconds or run a modal loop (a licence dialog), in which
        // this timer keeps firing. Acknowledge first, so the app does not mistake a slow editor
        // for a blocked worker and restart it, and never start a second editor from inside.
        if(editor!=editorSeen) {
            editorSeen=editor; __atomic_store_n(&shared->editorAck,editor,__ATOMIC_RELEASE);
            if(openingEditor) Process::makeForegroundProcess(); // Raise the dialog it waits in.
            else { const ScopedValueSetter<bool> opening(openingEditor,true); vm_juce_editor(plugin); }
        }
        auto snapshot=__atomic_load_n(&shared->snapshotCommand,__ATOMIC_ACQUIRE);
        const bool visible=vm_juce_editor_visible(plugin);
        // The mixer lets a silent plugin rest, but not while its window shows what it does.
        __atomic_store_n(&shared->editorVisible,(uint32_t)(visible?1:0),__ATOMIC_RELEASE);
        if(++tailTicks>=10) { tailTicks=0;__atomic_store_n(&shared->tailFrames,vm_juce_tail(plugin),__ATOMIC_RELEASE); }
        if(editorWasVisible && !visible) vm_return_focus_to_parent((int)getppid());
        if(snapshot!=snapshotSeen || (visible && ++snapshots>=20) || (editorWasVisible && !visible)) {
            snapshots=0;saveState();snapshotSeen=snapshot;
            __atomic_store_n(&shared->snapshotAck,snapshot,__ATOMIC_RELEASE);
        }
        // After the closing snapshot above: free the hidden editor so its UI stops running,
        // once it stayed hidden for a few ticks (and not inside a nested modal loop).
        if(visible) editorHiddenTicks=0;
        else if(editorHiddenTicks<editorReleaseTicks) ++editorHiddenTicks;
        else vm_juce_release_hidden_editor(plugin);
        editorWasVisible=visible;
    }
    void shutdown() override {
        stopTimer();quitting=true;
        if(wake!=SEM_FAILED)sem_post(wake);
        if(audio.joinable())audio.join();
        if(plugin)vm_juce_destroy(plugin);
        if(wake!=SEM_FAILED)sem_close(wake);
        if(shared)munmap(shared,sizeof(VMWorkerShared));
        if(fd>=0)close(fd);
    }
    void systemRequestedQuit() override {
        if(plugin)vm_juce_hide_editor(plugin);
        // Refusing to quit is right for a request aimed at the worker, but during logout,
        // restart or shutdown it cancels the whole operation. The state is saved for the app,
        // which is quitting (or restarts this worker if the logout is cancelled after all).
        if(vm_quitting_for_logout()) { if(plugin && audio.joinable())saveState(); quit(); }
    }
};
START_JUCE_APPLICATION(PluginWorker)
