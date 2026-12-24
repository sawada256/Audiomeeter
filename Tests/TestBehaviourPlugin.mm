// A stereo pass-through that misbehaves on request, for the worker's load, scan and editor
// tests. Every behaviour is off unless its environment variable is set; the worker inherits
// them from the test process.
//   AM_TEST_LOAD_SECONDS    block the message thread this long while being created
//   AM_TEST_LOAD_CRASH      abort while being created
//   AM_TEST_LOAD_REGULAR    ask for a Dock icon while being created
//   AM_TEST_EXIT_CRASH      abort when the process exits normally
//   AM_TEST_LOAD_DIALOG     show a modal alert while being created (closes itself after N s)
//   AM_TEST_EDITOR_DIALOG   show a modal alert while the editor is being created (same)
//   AM_TEST_VALUE           the state it starts with ("default" otherwise)
//   AM_TEST_ASYNC_STATE     apply a restored state half a second late, as some plugins do
//   AM_TEST_LOG             append one line per creation / editor creation / file command
//   AM_TEST_COMMAND         file polled by the open editor: one command, removed when done
#include <juce_audio_utils/juce_audio_utils.h>
#include <juce_gui_extra/juce_gui_extra.h>
#import <Cocoa/Cocoa.h>

static const char* setting(const char* name) { const char* value = getenv(name); return value && *value ? value : nullptr; }
static void record(NSString* line) {
    const char* path = setting("AM_TEST_LOG"); if (!path) return;
    if (FILE* file = fopen(path, "a")) { fprintf(file, "%s\n", line.UTF8String); fclose(file); }
}
static void modalAlert(const char* seconds) {
    NSAlert* alert = [[[NSAlert alloc] init] autorelease];
    alert.messageText = @"Audiomeeter test dialog";
    [NSApp performSelector:@selector(abortModal) withObject:nil afterDelay:atof(seconds) inModes:@[NSModalPanelRunLoopMode, NSDefaultRunLoopMode]];
    [alert runModal];
    [alert.window orderOut:nil];
}
static void press(NSString* key, NSWindow* window) {
    for (NSEventType type : { NSEventTypeKeyDown, NSEventTypeKeyUp })
        [NSApp postEvent:[NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:window.windowNumber context:nil characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:0] atStart:NO];
}

class TestEditor final : public juce::AudioProcessorEditor, private juce::Timer {
public:
    explicit TestEditor(juce::AudioProcessor& p) : AudioProcessorEditor(p) {
        record(@"editor");
        if (auto* seconds = setting("AM_TEST_EDITOR_DIALOG")) modalAlert(seconds);
        field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 200, 24)];
        field.stringValue = @"select me";
        native.setView(field); addAndMakeVisible(native);
        setSize(360, 200); startTimer(50);
    }
    ~TestEditor() override { native.setView(nullptr); [field release]; }
    void resized() override { native.setBounds(20, 20, 200, 24); }
    void paint(juce::Graphics& g) override { g.fillAll(juce::Colours::darkslategrey); }
private:
    void timerCallback() override {
        const char* path = setting("AM_TEST_COMMAND"); if (!path) return;
        NSString* file = @(path);
        NSString* command = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
        if (command == nil) return;
        [NSFileManager.defaultManager removeItemAtPath:file error:nil];
        NSWindow* window = field.window;
        if ([command isEqualToString:@"report"])
            record([NSString stringWithFormat:@"report active=%d key=%d miniaturizable=%d policy=%ld selected=%lu", NSApp.isActive, window.isKeyWindow,
                    (window.styleMask & NSWindowStyleMaskMiniaturizable) != 0, (long)NSApp.activationPolicy, (unsigned long)field.currentEditor.selectedRange.length]);
        else if ([command isEqualToString:@"focus"]) { [window makeFirstResponder:field]; field.currentEditor.selectedRange = NSMakeRange(0, 0); }
        else if ([command isEqualToString:@"regular"]) [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        else if ([command isEqualToString:@"logout"]) {
            // What loginwindow sends to every application, addressed to this process.
            NSAppleEventDescriptor* event = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass eventID:kAEQuitApplication
                targetDescriptor:[NSAppleEventDescriptor currentProcessDescriptor] returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
            [event setAttributeDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:kAEReallyLogOut] forKeyword:kAEQuitReason];
            [event sendEventWithOptions:NSAppleEventSendNoReply timeout:5 error:nil];
        }
        else if ([command hasPrefix:@"cmd-"]) press([command substringFromIndex:4], window);
    }
    juce::NSViewComponent native;
    NSTextField* field = nil;
};

class TestBehaviour final : public juce::AudioProcessor {
public:
    TestBehaviour() : AudioProcessor(BusesProperties().withInput("Input", juce::AudioChannelSet::stereo(), true).withOutput("Output", juce::AudioChannelSet::stereo(), true)) {
        record(@"create");
        if (auto* seconds = setting("AM_TEST_LOAD_SECONDS")) juce::Thread::sleep((int)(atof(seconds) * 1000));
        if (auto* seconds = setting("AM_TEST_LOAD_DIALOG")) modalAlert(seconds);
        if (setting("AM_TEST_LOAD_CRASH")) abort();
        if (setting("AM_TEST_LOAD_REGULAR")) [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        if (setting("AM_TEST_EXIT_CRASH")) atexit([] { abort(); });
    }
    const juce::String getName() const override { return "Audiomeeter Test Behaviour"; }
    void prepareToPlay(double, int) override {}
    void releaseResources() override {}
    void processBlock(juce::AudioBuffer<float>&, juce::MidiBuffer&) override {}
    bool isBusesLayoutSupported(const BusesLayout& layout) const override { return layout.getMainInputChannelSet() == juce::AudioChannelSet::stereo() && layout.getMainOutputChannelSet() == juce::AudioChannelSet::stereo(); }
    bool hasEditor() const override { return true; }
    juce::AudioProcessorEditor* createEditor() override { return new TestEditor(*this); }
    bool acceptsMidi() const override { return false; }
    bool producesMidi() const override { return false; }
    double getTailLengthSeconds() const override { return 0; }
    int getNumPrograms() override { return 1; }
    int getCurrentProgram() override { return 0; }
    void setCurrentProgram(int) override {}
    const juce::String getProgramName(int) override { return {}; }
    void changeProgramName(int, const juce::String&) override {}
    void getStateInformation(juce::MemoryBlock& state) override { state.replaceWith(value.data(), value.size()); }
    void setStateInformation(const void* data, int size) override {
        std::string restored(static_cast<const char*>(data), (size_t)size);
        if (setting("AM_TEST_ASYNC_STATE")) juce::Timer::callAfterDelay(500, [this, restored] { value = restored; });
        else value = restored;
    }
private:
    std::string value = setting("AM_TEST_VALUE") ? setting("AM_TEST_VALUE") : "default";
};
juce::AudioProcessor* JUCE_CALLTYPE createPluginFilter() { return new TestBehaviour; }
