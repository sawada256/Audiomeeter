#include <juce_audio_utils/juce_audio_utils.h>
#include "../Realtime/include/VMWorkerProtocol.h"
#include <cstring>
using namespace juce;
extern "C" void vm_configure_editor_clicks(void*,void*);
extern "C" void vm_release_editor_commands(void*);
extern "C" int vm_main_loop_nested(void);
extern "C" int vm_bundle_load_error(const char*,char*,int);
namespace {
constexpr int capacity = 4096;
struct EditorContent final : Component, private ComponentListener {
    std::unique_ptr<AudioProcessorEditor> editor;
    bool layingOut=false;
    explicit EditorContent(AudioProcessorEditor* e) : editor(e) {
        addAndMakeVisible(*editor);
        setSize(editor->getWidth(),editor->getHeight());
        editor->addComponentListener(this);
    }
    ~EditorContent() override { editor->removeComponentListener(this); }
    void resized() override {
        const ScopedValueSetter<bool> guard(layingOut,true);
        editor->setBounds(0,0,getWidth(),jmax(1,getHeight()));
    }
    void componentMovedOrResized(Component&,bool,bool resizedEditor) override {
        if(resizedEditor && !layingOut) setSize(editor->getWidth(),editor->getHeight());
    }
};
struct EditorWindow final : DocumentWindow {
    explicit EditorWindow(AudioProcessorEditor* editor)
        : DocumentWindow("VST3 - " + editor->getAudioProcessor()->getName(), Colours::darkgrey, DocumentWindow::maximiseButton|DocumentWindow::closeButton) {
        auto* content=new EditorContent(editor);
        setUsingNativeTitleBar(true); setContentOwned(content,true);
        centreWithSize(content->getWidth(),content->getHeight()); setVisible(true);
    }
    void closeButtonPressed() override { setVisible(false); }
    bool keyPressed(const KeyPress& key) override {
        if(key.getModifiers().isCommandDown() && (key.getKeyCode()=='w' || key.getKeyCode()=='W')) { setVisible(false);return true; }
        return DocumentWindow::keyPressed(key);
    }
};
struct TouchListener final : AudioProcessorListener {
    void (*callback)(void*, int) = nullptr;
    void* context = nullptr;
    void audioProcessorParameterChanged(AudioProcessor*, int index, float) override { if (callback) callback(context, index); }
    void audioProcessorChanged(AudioProcessor*, const ChangeDetails&) override {}
};
struct Plugin {
    std::unique_ptr<AudioPluginInstance> instance;
    std::unique_ptr<EditorWindow> editor;
    AudioBuffer<float> buffer;
    // The `frames`-long view of `buffer` handed to processBlock. Kept rather than built
    // per block: an AudioBuffer referring to 32 or more channels heap-allocates its
    // channel list, which must not happen on the render thread every block.
    AudioBuffer<float> view;
    int viewFrames = -1;
    MidiBuffer midi;
    std::string name, state, parameters, identifier;
    AudioProcessorParameter* bypass = nullptr;
    bool bypassOn = false;
    // Dry history for latency-matched soft bypass of plugins without a bypass parameter.
    AudioBuffer<float> dry;
    int dryPosition = 0;
    TouchListener touch;
    explicit Plugin(std::unique_ptr<AudioPluginInstance> p) : instance(std::move(p)), name(instance->getName().toStdString()) {
        buffer.setSize(jmax(instance->getTotalNumInputChannels(), instance->getTotalNumOutputChannels()), capacity);
        // A MidiBuffer event costs 6 header bytes plus its data; reserve room for a full
        // MIDI ring (VMW_MIDI_EVENTS) so a burst never grows it on the render thread.
        midi.ensureSize(VMW_MIDI_EVENTS * 16);
        bypass = instance->getBypassParameter();
        // Sized for the largest latency the transport accepts, not the latency at load:
        // restoring state (after construction) or a runtime change can raise it, and the
        // bypassed signal would then be clamped short of the latency the host compensates.
        // Only plugins without a bypass parameter use it; the rest bypass themselves.
        if (bypass == nullptr) { dry.setSize(2, VMW_MAX_LATENCY + capacity + 1); dry.clear(); }
        instance->addListener(&touch);
    }
    ~Plugin() { instance->removeListener(&touch); vm_release_editor_commands(this); editor.reset(); instance->releaseResources(); }
};
}
extern "C" {
int vm_juce_part_count(void*);
// Creates and prepares one class of a bundle, or returns nullptr and sets `message`.
static Plugin* vm_create_class(VST3PluginFormat& format, const PluginDescription& description, double rate, int block, String& message) {
    String reason;
    auto instance = format.createInstanceFromDescription(description, rate, block, reason);
    if (!instance) { message = "create:" + reason; return nullptr; }
    if (instance->getPluginDescription().isInstrument) { message = "instrument:"; return nullptr; }
    auto original = instance->getBusesLayout();
    if (original.inputBuses.isEmpty() || original.outputBuses.isEmpty()) { message = "layout:"; return nullptr; }
    bool accepted = false;
    // Auxiliary OUTPUT buses are the para-out parts. Only a plugin that follows
    // the para-out convention (main output named "Mix") gets them enabled, and
    // it still falls back to disabled. Other plugins may route audio away from
    // the main bus when an aux output is on, so they load exactly as before.
    const bool paraOut = instance->getBusCount(false) > 1 && instance->getBus(false, 0)->getName() == "Mix";
    for (int wantParts : {1, 0}) {
        if (wantParts && !paraOut) continue;
        for (int mainChannels : {2, 1}) {
            auto layout = original;
            layout.inputBuses.getReference(0) = AudioChannelSet::canonicalChannelSet(mainChannels);
            layout.outputBuses.getReference(0) = AudioChannelSet::canonicalChannelSet(mainChannels);
            for (int bus=1; bus<layout.inputBuses.size(); ++bus) {
                auto channels = instance->getBus(true, bus)->getDefaultLayout();
                layout.inputBuses.getReference(bus) = channels.isDisabled() ? AudioChannelSet::stereo() : channels;
            }
            for (int bus=1; bus<layout.outputBuses.size(); ++bus)
                layout.outputBuses.getReference(bus) = wantParts && bus <= VMW_MAX_PARTS
                                                           ? AudioChannelSet::stereo()
                                                           : AudioChannelSet::disabled();
            if (instance->setBusesLayout(layout)) { accepted = true; break; }
            layout = original;
            layout.inputBuses.getReference(0) = AudioChannelSet::canonicalChannelSet(mainChannels);
            layout.outputBuses.getReference(0) = AudioChannelSet::canonicalChannelSet(mainChannels);
            if (wantParts == 0 && instance->setBusesLayout(layout)) { accepted = true; break; }
        }
        if (accepted) break;
    }
    if (!accepted || instance->getMainBusNumInputChannels()>2 || instance->getMainBusNumOutputChannels()>2 || instance->getTotalNumInputChannels()>32 || instance->getTotalNumOutputChannels()>32) {
        message = "layout:"; return nullptr;
    }
    instance->setRateAndBufferSizeDetails(rate, block);
    instance->prepareToPlay(rate, block);
    return new Plugin(std::move(instance));
}
// The class an identifier from createIdentifierString() names: VST3-<name>-<path hash>-<uid>.
static bool vm_parse_identifier(const String& identifier, const String& path, PluginDescription& description) {
    const auto withoutUid = identifier.upToLastOccurrenceOf("-", false, false);
    const auto prefix = withoutUid.upToLastOccurrenceOf("-", false, false);
    if (!prefix.startsWith("VST3-") || prefix.length() <= 5) return false;
    description.pluginFormatName = "VST3";
    description.fileOrIdentifier = path;
    description.name = prefix.substring(5);
    description.uniqueId = identifier.fromLastOccurrenceOf("-", false, false).getHexValue32();
    return description.uniqueId != 0;
}
// On failure `error` is "<code>:<detail>"; the app turns the code into its own language.
// Codes: load, instrument, missing, create, layout.
void* vm_juce_create_named(const char* path, const char* identifier, double rate, int block, char* error, int errorSize) {
    initialiseJuce_GUI();
    VST3PluginFormat format;
    const auto file = String::fromUTF8(path), wanted = String::fromUTF8(identifier ? identifier : "");
    String message;
    // The identifier already names the class. Listing the bundle first would create every
    // class in it once more (dozens in a shell such as WaveShell) before loading the one.
    PluginDescription known;
    if (vm_parse_identifier(wanted, file, known))
        if (auto* plugin = vm_create_class(format, known, rate, block, message)) return plugin;
    // Nothing was created: renamed class, no identifier, or a broken bundle.
    if (message.isEmpty() || message.startsWith("create:")) {
        OwnedArray<PluginDescription> types;
        format.findAllTypesForFile(types, file);
        if (types.isEmpty()) {
            char reason[768] = {0}; vm_bundle_load_error(path, reason, sizeof(reason));
            message = "load:" + String::fromUTF8(reason);
        } else {
            bool effects = false, matched = false;
            for (auto* description : types) {
                if (description->isInstrument) continue;
                effects = true;
                // The class id survives an update that renames the plugin; its name does not.
                if (wanted.isNotEmpty() && description->createIdentifierString() != wanted && (known.uniqueId == 0 || description->uniqueId != known.uniqueId)) continue;
                matched = true;
                if (known.uniqueId != 0 && description->name == known.name) continue; // Just failed above.
                if (auto* plugin = vm_create_class(format, *description, rate, block, message)) return plugin;
            }
            if (!effects) message = "instrument:"; else if (!matched) message = "missing:";
        }
    }
    if (errorSize > 0) { std::strncpy(error, message.toRawUTF8(), (size_t)errorSize - 1); error[errorSize - 1] = 0; }
    return nullptr;
}
const char* vm_juce_identifier(void* p) {
    auto& plugin = *static_cast<Plugin*>(p);
    plugin.identifier = plugin.instance->getPluginDescription().createIdentifierString().toStdString();
    return plugin.identifier.c_str();
}
void* vm_juce_create(const char* path, double rate, int block, char* error, int errorSize) {
    return vm_juce_create_named(path, "", rate, block, error, errorSize);
}
// Why the last vm_juce_scan found no classes at all: "load:<system's reason>", or empty.
static std::string scanError;
const char* vm_juce_scan_error() { return scanError.c_str(); }
const char* vm_juce_scan(const char* path) {
    initialiseJuce_GUI();
    static std::string result;
    VST3PluginFormat format;
    OwnedArray<PluginDescription> types;
    format.findAllTypesForFile(types, String::fromUTF8(path));
    scanError.clear();
    if (types.isEmpty()) {
        char reason[768] = {0}; vm_bundle_load_error(path, reason, sizeof(reason));
        scanError = std::string("load:") + reason;
    }
    Array<var> entries;
    for (auto* description : types) {
        if (description->isInstrument) continue;
        auto* item = new DynamicObject();
        item->setProperty("name", description->name);
        item->setProperty("manufacturer", description->manufacturerName);
        item->setProperty("category", description->category);
        item->setProperty("identifier", description->createIdentifierString());
        item->setProperty("path", String::fromUTF8(path));
        entries.add(var(item));
    }
    result = JSON::toString(var(entries), true).toStdString();
    return result.c_str();
}
void vm_juce_destroy(void* p) { delete static_cast<Plugin*>(p); }
void vm_juce_prepare(void* p, double rate, int block) {
    auto& plugin = *static_cast<Plugin*>(p);
    plugin.instance->releaseResources();
    plugin.instance->setRateAndBufferSizeDetails(rate, block);
    plugin.instance->prepareToPlay(rate, block);
}
// Clears the plugin's internal buffers (VST3 deactivate/activate), as a DAW does when
// its transport restarts. Called on the worker render thread between blocks.
void vm_juce_reset(void* p) {
    auto& plugin = *static_cast<Plugin*>(p);
    const ScopedLock lock(plugin.instance->getCallbackLock());
    plugin.instance->reset();
    plugin.dry.clear(); plugin.dryPosition = 0;
}
// Fills the plugin's buffer for one block: interleaved stereo main input (downmixed for
// a mono main bus), the side signal on every auxiliary input, silence elsewhere. Only
// `frames` samples per channel are touched; the plugin never sees the rest.
static AudioBuffer<float>& vm_fill_block(Plugin& plugin, const float* audio, const float* side, int frames) {
    auto& instance = *plugin.instance;
    float* const* data = plugin.buffer.getArrayOfWritePointers();
    const int channels = plugin.buffer.getNumChannels();
    if (plugin.viewFrames != frames) { plugin.view.setDataToReferTo(data, channels, frames); plugin.viewFrames = frames; }
    for (int channel = 0; channel < channels; ++channel) FloatVectorOperations::clear(data[channel], frames);
    auto main = instance.getBusBuffer(plugin.buffer, true, 0);
    if (main.getNumChannels() == 1) {
        float* mono = main.getWritePointer(0);
        for (int i = 0; i < frames; ++i) mono[i] = (audio[i*2] + audio[i*2+1]) * .5f;
    } else if (main.getNumChannels() >= 2) {
        float* left = main.getWritePointer(0); float* right = main.getWritePointer(1);
        for (int i = 0; i < frames; ++i) { left[i] = audio[i*2]; right[i] = audio[i*2+1]; }
    }
    if (side) {
        for (int bus = 1; bus < instance.getBusCount(true); ++bus) {
            auto auxiliary = instance.getBusBuffer(plugin.buffer, true, bus);
            const int count = auxiliary.getNumChannels();
            for (int channel = 0; channel < count; ++channel) {
                float* target = auxiliary.getWritePointer(channel);
                if (count == 1) for (int i = 0; i < frames; ++i) target[i] = (side[i*2] + side[i*2+1]) * .5f;
                else for (int i = 0, offset = channel % 2; i < frames; ++i) target[i] = side[i*2+offset];
            }
        }
    }
    // A plugin may clear() the buffer it was given, which marks the view as clear and
    // would make AudioBuffer helpers (applyGain, addFrom...) skip the next block's audio.
    if (channels > 0) plugin.view.getWritePointer(0);
    return plugin.view;
}
static void vm_read_main_output(Plugin& plugin, AudioBuffer<float>& block, float* audio, int frames) {
    auto output = plugin.instance->getBusBuffer(block, false, 0);
    const float* left = output.getReadPointer(0);
    const float* right = output.getReadPointer(jmin(1, output.getNumChannels() - 1));
    for (int i = 0; i < frames; ++i) { audio[i*2] = left[i]; audio[i*2+1] = right[i]; }
}
void vm_juce_process_side(void* p, float* audio, const float* side, int frames) {
    if (frames <= 0 || frames > capacity) return;
    auto& plugin = *static_cast<Plugin*>(p);
    const ScopedLock lock(plugin.instance->getCallbackLock());
    auto& block = vm_fill_block(plugin, audio, side, frames);
    plugin.midi.clear(); plugin.instance->processBlock(block, plugin.midi);
    vm_read_main_output(plugin, block, audio, frames);
}
void vm_juce_process(void* p,float* audio,int frames) { vm_juce_process_side(p,audio,nullptr,frames); }
// Full render entry used by the worker: MIDI input and latency-preserving soft bypass.
// `parts` receives the plugin's auxiliary output buses, interleaved stereo and
// laid out one block after another, or nullptr when the caller does not want
// them. Parts are silent while bypassed: a part is the plugin's work, so there
// is no dry signal that belongs on it.
void vm_juce_process_ex(void* p,float* audio,const float* side,int frames,const uint32_t* midi,int midiCount,int softBypass,float* parts,int maxParts) {
    if (frames <= 0 || frames > capacity) return;
    auto& plugin = *static_cast<Plugin*>(p);
    const bool bypassed = softBypass != 0;
    if (plugin.bypass != nullptr) {
        if (bypassed != plugin.bypassOn) { plugin.bypass->setValue(bypassed ? 1.0f : 0.0f); plugin.bypassOn = bypassed; }
    } else {
        const int dryFrames = plugin.dry.getNumSamples();
        const int delay = jlimit(0, dryFrames - frames - 1, plugin.instance->getLatencySamples());
        // Always record the input, so switching to bypass outputs a continuous delayed signal.
        for (int i = 0; i < frames; ++i) {
            const int at = (plugin.dryPosition + i) % dryFrames;
            plugin.dry.setSample(0, at, audio[i*2]); plugin.dry.setSample(1, at, audio[i*2+1]);
        }
        if (bypassed) {
            for (int i = 0; i < frames; ++i) {
                const int at = (plugin.dryPosition + i - delay + dryFrames) % dryFrames;
                audio[i*2] = plugin.dry.getSample(0, at); audio[i*2+1] = plugin.dry.getSample(1, at);
            }
            plugin.dryPosition = (plugin.dryPosition + frames) % dryFrames;
            if (parts && maxParts > 0) std::memset(parts, 0, (size_t)maxParts*(size_t)frames*2*sizeof(float));
            return;
        }
        plugin.dryPosition = (plugin.dryPosition + frames) % dryFrames;
    }
    const ScopedLock lock(plugin.instance->getCallbackLock());
    auto& block = vm_fill_block(plugin, audio, side, frames);
    plugin.midi.clear();
    for (int i = 0; i < midiCount; ++i) {
        const uint8 bytes[3] = { (uint8)(midi[i] & 0xff), (uint8)((midi[i] >> 8) & 0x7f), (uint8)((midi[i] >> 16) & 0x7f) };
        const int kind = bytes[0] & 0xf0;
        if (kind < 0x80 || kind == 0xf0) continue;
        plugin.midi.addEvent(bytes, kind == 0xc0 || kind == 0xd0 ? 2 : 3, 0);
    }
    plugin.instance->processBlock(block,plugin.midi);
    vm_read_main_output(plugin, block, audio, frames);
    if (parts && maxParts > 0) {
        const int available = jmin(maxParts, vm_juce_part_count(p));
        for (int part = 0; part < maxParts; ++part) {
            float* destination = parts + (size_t)part*(size_t)frames*2;
            if (part >= available) { std::memset(destination,0,(size_t)frames*2*sizeof(float)); continue; }
            auto bus = plugin.instance->getBusBuffer(block,false,part+1);
            const float* left = bus.getReadPointer(0);
            const float* right = bus.getReadPointer(jmin(1, bus.getNumChannels()-1));
            for (int i=0;i<frames;++i) { destination[i*2]=left[i]; destination[i*2+1]=right[i]; }
        }
    }
}
int vm_juce_has_bypass(void* p) { return static_cast<Plugin*>(p)->bypass != nullptr; }
// Render thread: JUCE's hosted VST3 parameters queue the change for the next process call.
void vm_juce_set_parameter(void* p,int index,float value) {
    auto& parameters = static_cast<Plugin*>(p)->instance->getParameters();
    if (index >= 0 && index < parameters.size()) parameters[index]->setValue(jlimit(0.0f, 1.0f, value));
}
const char* vm_juce_parameters(void* p) {
    auto& plugin = *static_cast<Plugin*>(p);
    Array<var> entries;
    auto& parameters = plugin.instance->getParameters();
    for (int i = 0; i < jmin(parameters.size(), 2048); ++i) {
        auto* item = new DynamicObject();
        item->setProperty("index", i);
        item->setProperty("name", parameters[i]->getName(64));
        item->setProperty("value", parameters[i]->getValue());
        item->setProperty("automatable", parameters[i]->isAutomatable());
        entries.add(var(item));
    }
    plugin.parameters = JSON::toString(var(entries), true).toStdString();
    return plugin.parameters.c_str();
}
void vm_juce_set_touch_callback(void* p,void (*callback)(void*,int),void* context) {
    auto& plugin = *static_cast<Plugin*>(p); plugin.touch.context = context; plugin.touch.callback = callback;
}
// Enabled auxiliary output buses, which is what the para-out convention calls
// the parts. Capped at what the shared block can carry.
int vm_juce_part_count(void* p) {
    auto& instance=*static_cast<Plugin*>(p)->instance;
    int count=0;
    for (int bus=1; bus<instance.getBusCount(false) && count<VMW_MAX_PARTS; ++bus)
        if (instance.getChannelCountOfBus(false,bus)>0) ++count; else break;
    return count;
}
void vm_juce_part_name(void* p,int index,char* out,int size) {
    if (!out || size<=0) return;
    out[0]=0;
    auto& instance=*static_cast<Plugin*>(p)->instance;
    if (index<0 || index+1>=instance.getBusCount(false)) return;
    auto name=instance.getBus(false,index+1)->getName();
    std::strncpy(out,name.toRawUTF8(),(size_t)size-1); out[size-1]=0;
}
int vm_juce_side_channels(void* p) {
    auto& instance=*static_cast<Plugin*>(p)->instance;
    return instance.getTotalNumInputChannels()-instance.getMainBusNumInputChannels();
}
// Frames the plugin goes on sounding after its input ends; UINT32_MAX if it never stops.
uint32_t vm_juce_tail(void* p) {
    auto& plugin = *static_cast<Plugin*>(p);
    const double frames = plugin.instance->getTailLengthSeconds() * plugin.instance->getSampleRate();
    return frames >= 0 && frames < 4.0e9 ? (uint32_t)frames : UINT32_MAX; // Also for NaN.
}
int vm_juce_latency(void* p) { return static_cast<Plugin*>(p)->instance->getLatencySamples(); }
// The worker's timer runs in the common run loop modes, so it also fires inside a nested
// loop (a plugin's modal alert or file dialog, a menu). Deleting the editor there can
// free the plugin's view while its code is still on the stack; keep it until the loop ends.
static bool editorDeletionDeferred() {
    if (auto* modal = ModalComponentManager::getInstanceWithoutCreating())
        if (modal->getNumModalComponents() > 0) return true;
    return vm_main_loop_nested() != 0;
}
void vm_juce_editor(void* p) {
    auto& plugin = *static_cast<Plugin*>(p);
    // Inside a nested loop a hidden editor is shown again instead of being rebuilt.
    if (plugin.editor && !plugin.editor->isVisible() && !editorDeletionDeferred()) plugin.editor.reset();
    if (!plugin.editor) {
        auto* editor = plugin.instance->createEditorIfNeeded();
        if (!editor) editor = new GenericAudioProcessorEditor(*plugin.instance);
        plugin.editor = std::make_unique<EditorWindow>(editor);
    }
    plugin.editor->setVisible(true); plugin.editor->toFront(true);
    if (auto* peer=plugin.editor->getPeer()) vm_configure_editor_clicks(peer->getNativeHandle(),p);
}
// A hidden editor is only a hidden window: the plugin's view stays attached and keeps its
// meters, timers and GPU drawing running. Destroy it once hidden, as a DAW does when a
// plugin window is closed; reopening already built a new editor. Message thread only,
// never from inside the window's own callbacks, and never inside a nested loop.
void vm_juce_release_hidden_editor(void* p) {
    if (!p) return;
    auto& plugin = *static_cast<Plugin*>(p);
    if (plugin.editor && !plugin.editor->isVisible() && !editorDeletionDeferred()) plugin.editor.reset();
}
void vm_juce_hide_editor(void* p) { if(p) { auto& plugin=*static_cast<Plugin*>(p);if(plugin.editor)plugin.editor->setVisible(false); } }
int vm_juce_editor_visible(void* p) { auto& plugin=*static_cast<Plugin*>(p);return plugin.editor && plugin.editor->isVisible(); }
const char* vm_juce_name(void* p) { return static_cast<Plugin*>(p)->name.c_str(); }
const char* vm_juce_state(void* p) {
    auto& plugin = *static_cast<Plugin*>(p);
    // Like DAW hosts, read state on the message thread without the callback lock:
    // VST3 getState must be thread-safe, and holding the lock here stalled the
    // render thread for the whole serialization (large states caused dropouts/faults).
    MemoryBlock state; plugin.instance->getStateInformation(state);
    plugin.state = state.toBase64Encoding().toStdString(); return plugin.state.c_str();
}
void vm_juce_restore(void* p, const char* state) {
    const ScopedLock lock(static_cast<Plugin*>(p)->instance->getCallbackLock());
    MemoryBlock block;
    if (block.fromBase64Encoding(String::fromUTF8(state)) && block.getSize()>0)
        static_cast<Plugin*>(p)->instance->setStateInformation(block.getData(), (int)block.getSize());
}
}
