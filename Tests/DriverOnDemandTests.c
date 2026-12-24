// The VM_ON_DEMAND build of the driver (AUX2, B3): nothing is visible until it is published,
// every lookup agrees at each step, and the choice survives a restart of coreaudiod.
#include <assert.h>
#define VM_ON_DEMAND 1
#ifndef VM_DAW_DUPLEX
#define VM_DAW_DUPLEX 1 /* AUX2; build again with 0 for B3 */
#endif
#include "../Drivers/BlackHoleCore.c"

#define DRIVER gAudioServerPlugInDriverRef

// A host with real storage semantics that records what the driver announces.
static CFMutableDictionaryRef storage;
static OSStatus storageStatus;
static int storageWrites, configurationRequests;
static pthread_mutex_t noticeLock = PTHREAD_MUTEX_INITIALIZER;
static struct { AudioObjectID object; AudioObjectPropertySelector selector; } notices[64];
static int noticeCount;

static OSStatus hostChanged(AudioServerPlugInHostRef host, AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress* addresses) {
    (void)host;
    // Like the real host, look at the driver again from inside the notification: this
    // deadlocks if the driver announces a change while it holds its own locks.
    AudioObjectPropertyAddress list = {kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 size; assert(!BlackHole_GetPropertyDataSize(DRIVER, kObjectID_PlugIn, 0, &list, 0, NULL, &size));
    pthread_mutex_lock(&noticeLock);
    for (UInt32 i = 0; i < count; ++i) {
        assert(noticeCount < 64);
        notices[noticeCount].object = object; notices[noticeCount++].selector = addresses[i].mSelector;
    }
    pthread_mutex_unlock(&noticeLock);
    return 0;
}
static OSStatus hostCopy(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef* data) {
    (void)host; *data = CFDictionaryGetValue(storage, key);
    if (*data) CFRetain(*data);
    return 0;
}
static OSStatus hostWrite(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef data) {
    (void)host; ++storageWrites;
    if (!storageStatus) CFDictionarySetValue(storage, key, data);
    return storageStatus;
}
static OSStatus hostDelete(AudioServerPlugInHostRef host, CFStringRef key) { (void)host; CFDictionaryRemoveValue(storage, key); return 0; }
static OSStatus hostRequest(AudioServerPlugInHostRef host, AudioObjectID device, UInt64 action, void* info) {
    (void)host; (void)device; (void)action; (void)info; ++configurationRequests; return 0;
}
static AudioServerPlugInHostInterface host = {hostChanged, hostCopy, hostWrite, hostDelete, hostRequest};

static int seen(AudioObjectID object, AudioObjectPropertySelector selector) {
    int count = 0;
    pthread_mutex_lock(&noticeLock);
    for (int i = 0; i < noticeCount; ++i) count += notices[i].object == object && notices[i].selector == selector;
    pthread_mutex_unlock(&noticeLock);
    return count;
}
// Notifications are asynchronous; VM_PUBLISHED is in the last batch of each transition.
static void waitForTransitions(int count) {
    for (int i = 0; i < 2000 && seen(kObjectID_PlugIn, VM_PUBLISHED) < count; ++i) usleep(1000);
    assert(seen(kObjectID_PlugIn, VM_PUBLISHED) == count);
}
static void clearNotices(void) { pthread_mutex_lock(&noticeLock); noticeCount = 0; pthread_mutex_unlock(&noticeLock); }

static AudioObjectPropertyAddress global(AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return address;
}
static OSStatus set(CFTypeRef value) {
    AudioObjectPropertyAddress address = global(VM_PUBLISHED);
    return BlackHole_SetPropertyData(DRIVER, kObjectID_PlugIn, 1001, &address, 0, NULL, sizeof(value), &value);
}
static AudioObjectID translate(CFStringRef uid) {
    AudioObjectPropertyAddress address = global(kAudioPlugInPropertyTranslateUIDToDevice);
    AudioObjectID device = 99; UInt32 size = sizeof(device);
    assert(!BlackHole_GetPropertyData(DRIVER, kObjectID_PlugIn, 1001, &address, sizeof(uid), &uid, size, &size, &device));
    CFRelease(uid); return device;
}
static void checkList(AudioObjectID object, AudioObjectPropertySelector selector, UInt32 count, const AudioObjectID* expected) {
    AudioObjectPropertyAddress address = global(selector);
    AudioObjectID ids[8] = {0}; UInt32 size = 99;
    assert(!BlackHole_GetPropertyDataSize(DRIVER, object, 1001, &address, 0, NULL, &size) && size == count * sizeof(AudioObjectID));
    size = 99;
    assert(!BlackHole_GetPropertyData(DRIVER, object, 1001, &address, 0, NULL, sizeof(ids), &size, ids));
    assert(size == count * sizeof(AudioObjectID) && !memcmp(ids, expected, size));
    // A caller with room for one item gets at most one.
    ids[1] = 99;
    if (count) assert(!BlackHole_GetPropertyData(DRIVER, object, 1001, &address, 0, NULL, sizeof(AudioObjectID), &size, ids) && size == sizeof(AudioObjectID) && ids[1] == 99);
}
// Every way to find the device, or ask about it, gives the same answer.
static void checkVisible(bool visible) {
    const AudioObjectID owned[] = {kObjectID_Box, kObjectID_Device, kObjectID_Device2};
    checkList(kObjectID_PlugIn, kAudioPlugInPropertyDeviceList, visible ? 2 : 0, owned + 1);
    checkList(kObjectID_Box, kAudioBoxPropertyDeviceList, visible ? 2 : 0, owned + 1);
    checkList(kObjectID_PlugIn, kAudioObjectPropertyOwnedObjects, visible ? 3 : 1, owned);
    checkList(kObjectID_PlugIn, kAudioPlugInPropertyBoxList, 1, owned);
    assert(translate(get_device_uid()) == (visible ? kObjectID_Device : kAudioObjectUnknown));
    assert(translate(get_device2_uid()) == (visible ? kObjectID_Device2 : kAudioObjectUnknown));
    assert(translate(CFSTR("nobody")) == kAudioObjectUnknown);
    AudioObjectPropertyAddress address = global(VM_PUBLISHED);
    CFTypeRef value = NULL; UInt32 size = sizeof(value);
    assert(!BlackHole_GetPropertyData(DRIVER, kObjectID_PlugIn, 1001, &address, 0, NULL, size, &size, &value));
    assert(size == sizeof(value) && value == (visible ? kCFBooleanTrue : kCFBooleanFalse)); CFRelease(value);
    UInt32 number = 99; address = global(kAudioBoxPropertyAcquired); size = sizeof(number);
    assert(!BlackHole_GetPropertyData(DRIVER, kObjectID_Box, 1001, &address, 0, NULL, size, &size, &number) && number == visible);
    address = global(kAudioDevicePropertyDeviceIsAlive);
    for (AudioObjectID device = kObjectID_Device; device <= kObjectID_Device2; device += kObjectID_Device2 - kObjectID_Device) {
        number = 99; size = sizeof(number);
        assert(!BlackHole_GetPropertyData(DRIVER, device, 1001, &address, 0, NULL, size, &size, &number) && number == visible);
    }
}
static void checkTransitionNotices(bool published) {
    assert(seen(kObjectID_PlugIn, kAudioPlugInPropertyDeviceList) == 1);
    assert(seen(kObjectID_PlugIn, kAudioObjectPropertyOwnedObjects) == 1);
    assert(seen(kObjectID_Box, kAudioBoxPropertyAcquired) == 1);
    assert(seen(kObjectID_Box, kAudioBoxPropertyDeviceList) == 1);
    assert(seen(kObjectID_Device, kAudioDevicePropertyDeviceIsAlive) == !published);
    assert(seen(kObjectID_Device2, kAudioDevicePropertyDeviceIsAlive) == !published);
}
// coreaudiod restarting: a new process, so static state returns to its initial value and
// only the host's storage is left.
static void restart(void) {
    gBox_Acquired = kBox_Aquired; gPlugIn_Host = NULL;
    assert(!BlackHole_Initialize(DRIVER, &host));
}
static void transfer(AudioObjectID writer, AudioObjectID reader, Float64 at, float level) {
    AudioServerPlugInIOCycleInfo cycle = {0}; cycle.mOutputTime.mSampleTime = cycle.mInputTime.mSampleTime = at;
    float sent[8], received[8];
    for (int i = 0; i < 8; ++i) { sent[i] = level * (i + 1); received[i] = 9; }
    assert(!BlackHole_DoIOOperation(DRIVER, writer, kObjectID_Stream_Output, 0, kAudioServerPlugInIOOperationWriteMix, 4, &cycle, sent, NULL));
    assert(!BlackHole_DoIOOperation(DRIVER, reader, kObjectID_Stream_Input, 0, kAudioServerPlugInIOOperationReadInput, 4, &cycle, received, NULL));
    assert(!memcmp(sent, received, sizeof(sent)));
}

int main(void) {
    storage = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    assert(!BlackHole_Initialize(DRIVER, &host));

    // Fresh install: no device, but the switch is declared and settable.
    checkVisible(false);
    AudioObjectPropertyAddress address = global(kAudioObjectPropertyCustomPropertyInfoList);
    AudioServerPlugInCustomPropertyInfo info = {0}; UInt32 size = 0; Boolean settable = true;
    assert(BlackHole_HasProperty(DRIVER, kObjectID_PlugIn, 1001, &address));
    assert(!BlackHole_IsPropertySettable(DRIVER, kObjectID_PlugIn, 1001, &address, &settable) && !settable);
    assert(!BlackHole_GetPropertyDataSize(DRIVER, kObjectID_PlugIn, 1001, &address, 0, NULL, &size) && size == sizeof(info));
    assert(!BlackHole_GetPropertyData(DRIVER, kObjectID_PlugIn, 1001, &address, 0, NULL, size, &size, &info) && size == sizeof(info));
    assert(info.mSelector == VM_PUBLISHED && info.mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList && !info.mQualifierDataType);
    address = global(VM_PUBLISHED);
    assert(BlackHole_HasProperty(DRIVER, kObjectID_PlugIn, 1001, &address));
    assert(!BlackHole_IsPropertySettable(DRIVER, kObjectID_PlugIn, 1001, &address, &settable) && settable);
    assert(!BlackHole_GetPropertyDataSize(DRIVER, kObjectID_PlugIn, 1001, &address, 0, NULL, &size) && size == sizeof(CFTypeRef));
    assert(!BlackHole_HasProperty(DRIVER, kObjectID_Device, 1001, &address));
    assert(BlackHole_StartIO(DRIVER, kObjectID_Device, 0) != 0 && !gRingBuffer && !gDevice_IOIsRunning);

    // Malformed values change nothing.
    assert(set(NULL) && set(CFSTR("yes")));
    char small = 1;
    assert(BlackHole_SetPropertyData(DRIVER, kObjectID_PlugIn, 1001, &address, 0, NULL, sizeof(small), &small));
    checkVisible(false); assert(!storageWrites);

    // Publishing: visible when the call returns, announced once, remembered.
    assert(!set(kCFBooleanTrue));
    checkVisible(true); waitForTransitions(1); checkTransitionNotices(true);
    assert(storageWrites == 1 && !configurationRequests);
    assert(!set(kCFBooleanTrue)); usleep(20000); // already on
    assert(storageWrites == 1 && seen(kObjectID_PlugIn, VM_PUBLISHED) == 1);

    restart(); checkVisible(true);

    // Both directions carry audio (AUX2: two rings; B3: the endpoints share one).
    assert(!BlackHole_StartIO(DRIVER, kObjectID_Device, 0) && !BlackHole_StartIO(DRIVER, kObjectID_Device2, 0));
    transfer(kObjectID_Device, kObjectID_Device2, 512, .1f);
    transfer(kObjectID_Device2, kObjectID_Device, 512, -.1f);

    // Unpublishing under running IO: cycles in flight still work, no new IO starts, and the
    // host's teardown (StopIO, RemoveDeviceClient) is honoured, releasing the rings.
    AudioServerPlugInClientInfo client = {0}; client.mClientID = 7; client.mProcessID = 1001;
    assert(!BlackHole_AddDeviceClient(DRIVER, kObjectID_Device, &client));
    clearNotices(); assert(!set(kCFBooleanFalse));
    checkVisible(false); waitForTransitions(1); checkTransitionNotices(false);
    transfer(kObjectID_Device, kObjectID_Device2, 516, .1f);
    assert(BlackHole_StartIO(DRIVER, kObjectID_Device, 1) != 0 && gDevice_IOIsRunning == 1);
    Float64 sample; UInt64 hostTime, seed;
    assert(!BlackHole_GetZeroTimeStamp(DRIVER, kObjectID_Device, 0, &sample, &hostTime, &seed));
    assert(!BlackHole_StopIO(DRIVER, kObjectID_Device, 0) && !BlackHole_StopIO(DRIVER, kObjectID_Device2, 0));
    assert(!gRingBuffer);
#if VM_DAW_DUPLEX
    assert(!gReturnRingBuffer);
#endif
    assert(!BlackHole_RemoveDeviceClient(DRIVER, kObjectID_Device, &client) && atomic_load(&gVMClients[0].pid) == 0);
    restart(); checkVisible(false);

    // The box's standard property is the same switch, and IO works after publishing again.
    clearNotices(); address = global(kAudioBoxPropertyAcquired); UInt32 on = 1;
    assert(!BlackHole_SetPropertyData(DRIVER, kObjectID_Box, 1001, &address, 0, NULL, sizeof(on), &on));
    checkVisible(true); waitForTransitions(1); checkTransitionNotices(true);
    assert(!BlackHole_StartIO(DRIVER, kObjectID_Device, 0)); transfer(kObjectID_Device, kObjectID_Device2, 1024, .2f);
    assert(!BlackHole_StopIO(DRIVER, kObjectID_Device, 0));

    // Storage failing costs persistence, not the switch.
    clearNotices(); storageStatus = kAudioHardwareUnspecifiedError;
    assert(!set(kCFBooleanFalse)); checkVisible(false); waitForTransitions(1); storageStatus = 0;
    restart(); checkVisible(true);

    // Concurrent switching: what is stored is what is in effect.
    clearNotices();
    for (int round = 0; round < 200; ++round) {
        dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) { assert(!set(i & 1 ? kCFBooleanTrue : kCFBooleanFalse)); });
        assert(CFDictionaryGetValue(storage, CFSTR("box acquired")) == (VMIsPublished() ? kCFBooleanTrue : kCFBooleanFalse));
        usleep(200); clearNotices();
    }
    assert(!configurationRequests);
    printf("On-demand driver (%s) passed: hidden by default, consistent lookups, notifications, IO, teardown, persistence\n", VM_DAW_DUPLEX ? "AUX2, duplex" : "B3");
    fflush(stdout); _exit(0); // late notifications of the switching loop may still be queued
}
