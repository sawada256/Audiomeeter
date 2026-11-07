#include <juce_audio_utils/juce_audio_utils.h>

/**
 * Deterministic para-out plugin for the part-routing tests.
 *
 * Follows the audiocore::paraout convention: a Mix bus that is always on, and
 * part buses that default to disabled. The parts are fixed fractions of the
 * input so a test can tell them apart by amplitude alone, and the main output
 * is the input unchanged so the ordinary path stays easy to assert.
 *
 * Latency is zero on purpose. The insert still costs one block of IPC delay,
 * and that is the only delay a test then has to account for.
 */
class TestStem final : public juce::AudioProcessor {
public:
    TestStem() : AudioProcessor(BusesProperties()
                                    .withInput("Input", juce::AudioChannelSet::stereo(), true)
                                    .withOutput("Mix", juce::AudioChannelSet::stereo(), true)
                                    .withOutput("Low", juce::AudioChannelSet::stereo(), false)
                                    .withOutput("High", juce::AudioChannelSet::stereo(), false)) {
        setLatencySamples(0);
    }
    const juce::String getName() const override { return "Audiomeeter Test Stem"; }
    void prepareToPlay(double,int) override {}
    void releaseResources() override {}
    bool isBusesLayoutSupported(const BusesLayout& layout) const override {
        if (layout.getMainInputChannelSet() != juce::AudioChannelSet::stereo()) return false;
        if (layout.getMainOutputChannelSet() != juce::AudioChannelSet::stereo()) return false;
        for (int bus = 1; bus < layout.outputBuses.size(); ++bus) {
            const auto set = layout.outputBuses[bus];
            if (!(set.isDisabled() || set == juce::AudioChannelSet::stereo())) return false;
        }
        return true;
    }
    void processBlock(juce::AudioBuffer<float>& buffer, juce::MidiBuffer&) override {
        auto input = getBusBuffer(buffer, true, 0);
        const int frames = buffer.getNumSamples();
        float left[8192] = {}, right[8192] = {};
        const int safe = juce::jmin(frames, 8192);
        for (int i = 0; i < safe; ++i) { left[i] = input.getSample(0, i); right[i] = input.getSample(1, i); }
        // Parts first: the main bus may alias the same memory as a part bus.
        const float scale[2] = { 0.25f, 0.5f };
        for (int part = 0; part < 2; ++part) {
            if (part + 1 >= getBusCount(false)) break;
            auto bus = getBusBuffer(buffer, false, part + 1);
            if (bus.getNumChannels() < 2) continue;
            for (int i = 0; i < safe; ++i) {
                bus.setSample(0, i, left[i] * scale[part]);
                bus.setSample(1, i, right[i] * scale[part]);
            }
        }
        auto mix = getBusBuffer(buffer, false, 0);
        for (int i = 0; i < safe; ++i) { mix.setSample(0, i, left[i]); mix.setSample(1, i, right[i]); }
    }
    bool hasEditor() const override { return false; }
    juce::AudioProcessorEditor* createEditor() override { return nullptr; }
    bool acceptsMidi() const override { return false; }
    bool producesMidi() const override { return false; }
    double getTailLengthSeconds() const override { return 0; }
    int getNumPrograms() override { return 1; }
    int getCurrentProgram() override { return 0; }
    void setCurrentProgram(int) override {}
    const juce::String getProgramName(int) override { return {}; }
    void changeProgramName(int,const juce::String&) override {}
    void getStateInformation(juce::MemoryBlock&) override {}
    void setStateInformation(const void*,int) override {}
};
juce::AudioProcessor* JUCE_CALLTYPE createPluginFilter() { return new TestStem; }
