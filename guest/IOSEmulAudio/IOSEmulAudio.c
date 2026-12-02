// IOSEmulAudio: a CoreAudio HAL plug-in (AudioServerPlugIn) for the emulated iPhone.
//
// The emulated codec path (MCA + DMA) needs iOS to fill each hardware block in real time, which an
// emulated CPU often cannot. This plug-in is a speaker device of its own: iOS's audio server mixes
// into it, and each mixed buffer goes straight to the emulator with the IOSEmul hypercall
// (HINT #127, IOS_HCALL_AUDIO_WRITE, qemu/patches/inferno/0146), where the app plays it. Nothing
// in the guest waits on hardware timing.
//
// The object and property layout follows Apple's NullAudio sample and the UniXNU-picasso HAL
// plug-in (hal/PicassoAudioPlugIn.c, BSD-2-Clause-Patent). VirtualAudio admits a built-in speaker
// only with the speaker-protection tap of the real one (iOS 14 VirtualAudio: exactly two input streams, the
// second with 'taps' set), so the device has two silent input streams as well. It runs at 48 kHz
// like the real speaker and converts to the 44.1 kHz the app plays.
//
// Built by scripts/build-guest-audio.sh; the installer puts it in place of CarPlayHalogen.driver's
// executable (GuestAudio.swift) and adds its CDHash to the trust cache.
#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <math.h>

enum { kPlugIn = kAudioObjectPlugInObject, kDevice = 2, kStream = 3, kVolume = 4, kMute = 5,
       kInStream = 6, kTapStream = 7, kLastObject = kTapStream };
// Legacy device-level aliases (CoreAudio/AudioHardware.h) that VirtualAudio's port controls read.
enum { kDeviceVolumeScalar = 'volm', kDeviceVolumeDecibels = 'vold', kDeviceVolumeRangeDecibels = 'vdb#',
       kDeviceMute = 'mute' };
// VirtualAudio's speaker tap: 'taps' on the tap stream, 'tapd' (enable) on the device.
enum { kStreamIsTap = 'taps', kDeviceTapEnable = 'tapd' };

// Not "Speaker": the codec publishes that. VirtualAudio, patched (GuestAudio.swift), takes the
// device with this UID as the built-in speaker.
#define kDeviceUID "Speake"
#define kModelUID "IOSEmulAudioModel"
static const Float64 kRates[] = {48000, 44100};
static const Float64 kOutRate = 44100;       // the app's ring and player expect 44.1 kHz S16 stereo
static const UInt32 kZeroPeriod = 16384;     // frames between zero time stamps
static const UInt32 kSafetyFrames = 512;
static const UInt32 kLatencyFrames = 2048;
static const Float32 kMinDb = -40;

// ---- hypercalls -------------------------------------------------------------------------------
enum { HCALL_PING = 0, HCALL_AUDIO_WRITE = 18, HCALL_AUDIO_STATUS = 19 };

static inline uint64_t hcall(uint64_t number, uint64_t a0, uint64_t a1, uint64_t *r1) {
    register uint64_t x0 __asm__("x0") = a0;
    register uint64_t x1 __asm__("x1") = a1;
    register uint64_t x2 __asm__("x2") = 0;
    register uint64_t x16 __asm__("x16") = number;
    __asm__ volatile("hint #127" : "+r"(x0), "+r"(x1), "+r"(x2) : "r"(x16) : "memory");
    if (r1) *r1 = x1;
    return x0;
}

// On real hardware HINT #127 is a NOP and x0 comes back unchanged.
static bool emulatorPresent(void) {
    uint64_t version = 0;
    return hcall(HCALL_PING, 0, 0, &version) == 0x494f5347 && version >= 1;
}

// ---- state --------------------------------------------------------------------------------------
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint gRefs = 1;
static AudioServerPlugInHostRef gHost;
static bool gPresent;
static UInt32 gIoUsers;
static Float64 gTicksPerFrame;
static uint64_t gOrigin, gSeed = 1;
static Float64 gRate = 48000;
static Float32 gVolume = 1.0f;
static bool gMuted;
static UInt32 gTapEnabled = 1;
static atomic_bool gHalAddedInput;  // the HAL has given the device an input stream of its own
static UInt32 gStreamActive[3] = {1, 1, 1};  // output, input, tap
static os_log_t gLog;
static UInt64 gWritten;                      // frames handed over since IO started
#define LOG(...) os_log(gLog, "IOSEmulAudio: " __VA_ARGS__)
static int16_t gPcm[4096 * 2];               // one hypercall's worth (16 KiB)
static UInt32 gPcmFrames;
// Linear resampler (gRate -> kOutRate): position past the previous input frame, and that frame.
static double gPos;
static float gPrev[2];

static bool isStream(AudioObjectID o) { return o == kStream || o == kInStream || o == kTapStream; }
static UInt32 *streamActive(AudioObjectID o) { return &gStreamActive[o == kStream ? 0 : o == kInStream ? 1 : 2]; }
static bool validRate(Float64 r) { return r == kRates[0] || r == kRates[1]; }
static void setRate(Float64 r) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    gRate = r;
    gTicksPerFrame = 1e9 / r * tb.denom / tb.numer;
}

static Float32 toDb(Float32 v) { v = v < 0 ? 0 : v > 1 ? 1 : v; return kMinDb * (1 - v) * (1 - v); }
static Float32 toScalar(Float32 d) { return d <= kMinDb ? 0 : d >= 0 ? 1 : 1 - sqrtf(d / kMinDb); }
static Float32 gain(void) { return gMuted || gVolume <= 0 ? 0 : powf(10, toDb(gVolume) / 20); }

static AudioStreamBasicDescription streamFormat(Float64 rate) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = f.mBytesPerFrame = 8;
    f.mFramesPerPacket = 1;
    f.mChannelsPerFrame = 2;
    f.mBitsPerChannel = 32;
    return f;
}

// ---- IUnknown -----------------------------------------------------------------------------------
static AudioServerPlugInDriverInterface gInterface;
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;

static HRESULT QueryInterface(void *self, REFIID uuid, LPVOID *out) {
    (void)self;
    if (!out) return E_POINTER;
    *out = NULL;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    HRESULT rc = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefs, 1);
        *out = &gInterfacePtr;
        rc = S_OK;
    }
    CFRelease(requested);
    return rc;
}
static ULONG AddRef(void *self) { (void)self; return atomic_fetch_add(&gRefs, 1) + 1; }
static ULONG Release(void *self) { (void)self; unsigned r = atomic_load(&gRefs); if (r) r = atomic_fetch_sub(&gRefs, 1) - 1; return r; }

// ---- plug-in --------------------------------------------------------------------------------------
// Diagnostics: watch the HAL's device list from inside mediaserverd and log every device once, and
// every aggregate (VirtualAudio's route devices) each time it changes, with its sub-devices and
// streams. Found at run time so the plug-in does not link the HAL client API.
typedef OSStatus (*GetDataFn)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *, void *);
typedef OSStatus (*AddListenerFn)(AudioObjectID, const AudioObjectPropertyAddress *, AudioObjectPropertyListenerProc, void *);
static GetDataFn gGetData;
static AddListenerFn gAddListener;
static pthread_mutex_t gSpyLock = PTHREAD_MUTEX_INITIALIZER;

static void spyString(AudioObjectID o, AudioObjectPropertySelector s, char *out, size_t n) {
    AudioObjectPropertyAddress a = {s, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster};
    CFStringRef str = NULL;
    UInt32 size = sizeof str;
    out[0] = 0;
    if (gGetData(o, &a, 0, NULL, &size, &str) == 0 && str) {
        CFStringGetCString(str, out, (CFIndex)n, kCFStringEncodingUTF8);
        CFRelease(str);
    }
}

static UInt32 spyIDs(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope scope,
                     AudioObjectID *ids, UInt32 max) {
    AudioObjectPropertyAddress a = {s, scope, kAudioObjectPropertyElementMaster};
    UInt32 size = max * (UInt32)sizeof *ids;
    if (gGetData(o, &a, 0, NULL, &size, ids) != 0) return 0;
    return size / (UInt32)sizeof *ids;
}

static UInt32 spyU32(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = {s, scope, kAudioObjectPropertyElementMaster};
    UInt32 v = 0xffffffff, size = sizeof v;
    gGetData(o, &a, 0, NULL, &size, &v);
    return v;
}

static void spyStreams(AudioObjectID dev, const char *what) {
    static const AudioObjectPropertyScope scopes[2] = {kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput};
    for (int k = 0; k < 2; ++k) {
        AudioObjectID st[16];
        UInt32 n = spyIDs(dev, kAudioDevicePropertyStreams, scopes[k], st, 16);
        char line[400];
        int len = snprintf(line, sizeof line, "%s %u %s streams %u:", what, dev, k ? "in" : "out", n);
        for (UInt32 i = 0; i < n && len < (int)sizeof line - 40; ++i)
            len += snprintf(line + len, sizeof line - (size_t)len, " %u(ch %u dir %u taps %u)", st[i],
                            spyU32(st[i], kAudioStreamPropertyStartingChannel, kAudioObjectPropertyScopeGlobal),
                            spyU32(st[i], kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal),
                            spyU32(st[i], kStreamIsTap, kAudioObjectPropertyScopeGlobal));
        LOG("spy %{public}s", line);
    }
}

static void spyAggregate(AudioObjectID agg) {
    char name[96], uid[96];
    spyString(agg, kAudioObjectPropertyName, name, sizeof name);
    AudioObjectID subs[8];
    UInt32 n = spyIDs(agg, kAudioAggregateDevicePropertyActiveSubDeviceList, kAudioObjectPropertyScopeGlobal, subs, 8);
    LOG("spy aggregate %u '%{public}s': %u sub-devices", agg, name, n);
    spyStreams(agg, "aggregate");
    for (UInt32 i = 0; i < n; ++i) {
        spyString(subs[i], kAudioDevicePropertyDeviceUID, uid, sizeof uid);
        LOG("spy   sub-device %u uid '%{public}s'", subs[i], uid);
        spyStreams(subs[i], "  sub-device");
    }
}

static OSStatus spyAggregateChanged(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c) {
    (void)n; (void)c;
    static UInt32 dumps;
    if (a[0].mSelector != kAudioDevicePropertyStreams &&
        a[0].mSelector != kAudioAggregateDevicePropertyActiveSubDeviceList) return 0;
    pthread_mutex_lock(&gSpyLock);
    if (dumps++ < 60) spyAggregate(o);
    pthread_mutex_unlock(&gSpyLock);
    return 0;
}

static OSStatus spyDevicesChanged(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c) {
    (void)o; (void)n; (void)a; (void)c;
    static AudioObjectID seen[256];
    static UInt32 nSeen;
    AudioObjectID devs[64];
    pthread_mutex_lock(&gSpyLock);
    UInt32 count = spyIDs(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, devs, 64);
    for (UInt32 i = 0; i < count; ++i) {
        bool known = false;
        for (UInt32 j = 0; j < nSeen; ++j) known |= seen[j] == devs[i];
        if (known || nSeen == sizeof seen / sizeof *seen) continue;
        seen[nSeen++] = devs[i];
        char name[96], uid[96];
        spyString(devs[i], kAudioObjectPropertyName, name, sizeof name);
        spyString(devs[i], kAudioDevicePropertyDeviceUID, uid, sizeof uid);
        LOG("spy device %u '%{public}s' uid '%{public}s' class '%x'", devs[i], name, uid,
            spyU32(devs[i], kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal));
        if (spyU32(devs[i], kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal) == kAudioAggregateDeviceClassID) {
            spyAggregate(devs[i]);
            static const AudioObjectPropertyAddress watch[2] = {
                {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeWildcard, kAudioObjectPropertyElementWildcard},
                {kAudioAggregateDevicePropertyActiveSubDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster}};
            gAddListener(devs[i], &watch[0], spyAggregateChanged, NULL);
            gAddListener(devs[i], &watch[1], spyAggregateChanged, NULL);
        } else {
            spyStreams(devs[i], "device");
        }
    }
    pthread_mutex_unlock(&gSpyLock);
    return 0;
}

// Our own device as the HAL sees it: log its streams whenever they change, often at first.
static void *spyOwn(void *arg) {
    (void)arg;
    char last[400] = "";
    for (int i = 0; i < 3000; ++i) {
        usleep(i < 1200 ? 100000 : 1000000);
        // VirtualAudio hides the physical devices from the HAL's device list and UID lookup: find
        // ours by asking each object ID for its UID.
        static AudioObjectID dev;
        for (AudioObjectID id = 2; !dev && id < 400; ++id) {
            char u[32];
            spyString(id, kAudioDevicePropertyDeviceUID, u, sizeof u);
            if (!strcmp(u, kDeviceUID)) dev = id;
        }
        if (!dev) continue;
        AudioObjectID in[16], out[16];
        UInt32 ni = spyIDs(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, in, 16);
        UInt32 no = spyIDs(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, out, 16);
        char line[400];
        int len = snprintf(line, sizeof line, "device %u: out", dev);
        for (UInt32 k = 0; k < no && len < 300; ++k) len += snprintf(line + len, sizeof line - (size_t)len, " %u", out[k]);
        len += snprintf(line + len, sizeof line - (size_t)len, ", in");
        for (UInt32 k = 0; k < ni && len < 300; ++k) len += snprintf(line + len, sizeof line - (size_t)len, " %u", in[k]);
        if (strcmp(line, last)) {
            // The HAL changed the device's streams behind VirtualAudio's back: say the streams
            // changed so it reads them again.
            if (last[0] && gHost && ni >= 3 && !atomic_load(&gHalAddedInput)) {
                atomic_store(&gHalAddedInput, true);
                AudioObjectPropertyAddress changed[3] = {
                    {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster},
                    {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMaster},
                    {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMaster}};
                gHost->PropertiesChanged(gHost, kDevice, 3, changed);
                LOG("spy own: the HAL added an input stream; withdrew ours and told the host");
            }
            strcpy(last, line);
            LOG("spy own %{public}s", line);
        }
    }
    return NULL;
}

static void *spyStart(void *arg) {
    (void)arg;
    pthread_t t;
    if (pthread_create(&t, NULL, spyOwn, NULL) == 0) pthread_detach(t);
    // The HAL is still loading plug-ins while Initialize runs; start once it is up.
    sleep(20);
    static const AudioObjectPropertyAddress devices = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                                       kAudioObjectPropertyElementMaster};
    OSStatus rc = gAddListener(kAudioObjectSystemObject, &devices, spyDevicesChanged, NULL);
    LOG("spy listening for devices: %d", (int)rc);
    spyDevicesChanged(kAudioObjectSystemObject, 1, &devices, NULL);
    return NULL;
}

static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host) {
    (void)d;
    gHost = host;
    gGetData = (GetDataFn)dlsym(RTLD_DEFAULT, "AudioObjectGetPropertyData");
    gAddListener = (AddListenerFn)dlsym(RTLD_DEFAULT, "AudioObjectAddPropertyListener");
    if (gGetData && gAddListener) {
        pthread_t t;
        if (pthread_create(&t, NULL, spyStart, NULL) == 0) pthread_detach(t);
    } else {
        LOG("spy: HAL client API not found");
    }
    return 0;
}
static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef a, const AudioServerPlugInClientInfo *b, AudioObjectID *c) {
    (void)d; (void)a; (void)b; (void)c; return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID o) {
    (void)d; (void)o; return kAudioHardwareUnsupportedOperationError;
}
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo *c) {
    (void)d; (void)c; return o == kDevice ? 0 : kAudioHardwareBadObjectError;
}
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo *c) {
    (void)d; (void)c; return o == kDevice ? 0 : kAudioHardwareBadObjectError;
}
// A sample rate change, requested from SetPropertyData; the action is the new rate.
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 a, void *i) {
    (void)d; (void)i;
    if (o != kDevice) return kAudioHardwareBadObjectError;
    if (!validRate((Float64)a)) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gLock);
    setRate((Float64)a);
    ++gSeed;
    pthread_mutex_unlock(&gLock);
    LOG("sample rate now %.0f", (Float64)a);
    return 0;
}
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 a, void *i) {
    (void)d; (void)o; (void)a; (void)i; return 0;
}

// ---- properties -----------------------------------------------------------------------------------
#define REPLY(type, value) do { if (inDataSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
    *(type *)outData = (value); *outDataSize = sizeof(type); return 0; } while (0)
#define REPLY_STR(s) REPLY(CFStringRef, CFSTR(s))

static bool isMasterOutput(const AudioObjectPropertyAddress *a) {
    return a->mScope == kAudioObjectPropertyScopeOutput && a->mElement == kAudioObjectPropertyElementMaster;
}

static bool hasProperty(AudioObjectID o, const AudioObjectPropertyAddress *a) {
    UInt32 s = a->mSelector;
    switch (s) {
    case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects: case kAudioObjectPropertyName:
        return o >= kPlugIn && o <= kLastObject;
    default: break;
    }
    switch (o) {
    case kPlugIn:
        return s == kAudioObjectPropertyManufacturer || s == kAudioPlugInPropertyDeviceList ||
               s == kAudioPlugInPropertyTranslateUIDToDevice || s == kAudioPlugInPropertyResourceBundle ||
               s == kAudioPlugInPropertyBoxList || s == kAudioPlugInPropertyClockDeviceList;
    case kDevice:
        switch (s) {
        case kDeviceVolumeScalar: case kDeviceVolumeDecibels: case kDeviceVolumeRangeDecibels: case kDeviceMute:
            return isMasterOutput(a);
        case kDeviceTapEnable:
            // Experiment: the HAL gives the device a third input stream of its own; see whether
            // offering 'tapd' is what makes it.
            return false;
        case kAudioObjectPropertyManufacturer: case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID:
        case kAudioObjectPropertyModelName: case kAudioDevicePropertyTransportType: case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain: case kAudioDevicePropertyDeviceIsAlive: case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency: case kAudioDevicePropertyStreams: case kAudioObjectPropertyControlList:
        case kAudioDevicePropertySafetyOffset: case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates: case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyPreferredChannelsForStereo: case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyZeroTimeStampPeriod: case kAudioDevicePropertyClockIsStable:
        case kAudioObjectPropertyCustomPropertyInfoList:
            return true;
        default: return false;
        }
    case kStream: case kInStream: case kTapStream:
        switch (s) {
        case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection: case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel: case kAudioStreamPropertyLatency: case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        case kStreamIsTap:
            return o != kStream;
        default: return false;
        }
    case kVolume:
        return s == kAudioControlPropertyScope || s == kAudioControlPropertyElement ||
               s == kAudioLevelControlPropertyScalarValue || s == kAudioLevelControlPropertyDecibelValue ||
               s == kAudioLevelControlPropertyDecibelRange || s == kAudioLevelControlPropertyConvertScalarToDecibels ||
               s == kAudioLevelControlPropertyConvertDecibelsToScalar;
    case kMute:
        return s == kAudioControlPropertyScope || s == kAudioControlPropertyElement || s == kAudioBooleanControlPropertyValue;
    default: return false;
    }
}

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)d; (void)pid;
    return a && hasProperty(o, a);
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid,
                                   const AudioObjectPropertyAddress *a, Boolean *out) {
    (void)d; (void)pid;
    if (!a || !out) return kAudioHardwareIllegalOperationError;
    if (!hasProperty(o, a)) return kAudioHardwareUnknownPropertyError;
    UInt32 s = a->mSelector;
    *out = (o == kDevice && (s == kDeviceVolumeScalar || s == kDeviceVolumeDecibels || s == kDeviceMute)) ||
           (o == kVolume && (s == kAudioLevelControlPropertyScalarValue || s == kAudioLevelControlPropertyDecibelValue)) ||
           (o == kMute && s == kAudioBooleanControlPropertyValue) ||
           (isStream(o) && (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat ||
                            s == kAudioStreamPropertyIsActive)) ||
           (o == kDevice && (s == kAudioDevicePropertyNominalSampleRate || s == kDeviceTapEnable));
    return 0;
}

static UInt32 ownedObjects(AudioObjectID o, AudioObjectPropertyScope scope, AudioObjectID *list) {
    UInt32 n = 0;
    if (o == kPlugIn) list[n++] = kDevice;
    else if (o == kDevice) {
        if (scope != kAudioObjectPropertyScopeInput) { list[n++] = kStream; list[n++] = kVolume; list[n++] = kMute; }
        // Input: VirtualAudio admits the speaker with two input streams, the second the tap. Once
        // it has, the HAL adds an input stream of its own (starting channel 1, first), so the plain
        // input stream is then withdrawn and the device keeps two (see spyOwn).
        if (scope != kAudioObjectPropertyScopeOutput) {
            if (!atomic_load(&gHalAddedInput)) list[n++] = kInStream;
            list[n++] = kTapStream;
        }
    }
    return n;
}

static OSStatus propertyData(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                             UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    const UInt32 s = a->mSelector;
    if (s == kAudioObjectPropertyOwnedObjects || (o == kDevice && (s == kAudioDevicePropertyStreams ||
                                                                   s == kAudioObjectPropertyControlList))) {
        AudioObjectID list[8];
        UInt32 n = ownedObjects(o, a->mScope, list), out = 0;
        for (UInt32 i = 0; i < n; ++i) {
            if (s == kAudioDevicePropertyStreams && !isStream(list[i])) continue;
            if (s == kAudioObjectPropertyControlList && isStream(list[i])) continue;
            if ((out + 1) * sizeof(AudioObjectID) > inDataSize) break;
            ((AudioObjectID *)outData)[out++] = list[i];
        }
        *outDataSize = out * (UInt32)sizeof(AudioObjectID);
        return 0;
    }
    if (s == kAudioObjectPropertyCustomPropertyInfoList || s == kAudioPlugInPropertyBoxList ||
        s == kAudioPlugInPropertyClockDeviceList) {
        *outDataSize = 0;
        return 0;
    }
    switch (o) {
    case kPlugIn:
        switch (s) {
        case kAudioObjectPropertyBaseClass: REPLY(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: REPLY(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: REPLY(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyName: REPLY_STR("IOSEmulAudio");
        case kAudioObjectPropertyManufacturer: REPLY_STR("IOSEmul");
        case kAudioPlugInPropertyDeviceList:
            if (inDataSize < sizeof(AudioObjectID) || !gPresent) { *outDataSize = 0; return 0; }
            REPLY(AudioObjectID, kDevice);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            CFStringRef uid = q && qs >= sizeof(CFStringRef) ? *(const CFStringRef *)q : NULL;
            REPLY(AudioObjectID, gPresent && uid && CFStringCompare(uid, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo
                                     ? kDevice : kAudioObjectUnknown);
        }
        case kAudioPlugInPropertyResourceBundle: REPLY_STR("");
        default: return kAudioHardwareUnknownPropertyError;
        }
    case kDevice:
        switch (s) {
        case kAudioObjectPropertyBaseClass: REPLY(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: REPLY(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: REPLY(AudioObjectID, kPlugIn);
        case kAudioObjectPropertyName: REPLY_STR("Speaker");
        case kAudioObjectPropertyManufacturer: REPLY_STR("IOSEmul");
        case kAudioDevicePropertyDeviceUID: REPLY_STR(kDeviceUID);
        case kAudioDevicePropertyModelUID: REPLY_STR(kModelUID);
        case kAudioObjectPropertyModelName: REPLY_STR("Speaker");
        case kDeviceVolumeScalar: REPLY(Float32, gVolume);
        case kDeviceVolumeDecibels: REPLY(Float32, toDb(gVolume));
        case kDeviceVolumeRangeDecibels: REPLY(AudioValueRange, ((AudioValueRange){kMinDb, 0}));
        case kDeviceMute: REPLY(UInt32, gMuted);
        case kDeviceTapEnable: REPLY(UInt32, gTapEnabled);
        case kAudioDevicePropertyTransportType: REPLY(UInt32, kAudioDeviceTransportTypeBuiltIn);
        case kAudioDevicePropertyRelatedDevices: REPLY(AudioObjectID, kDevice);
        case kAudioDevicePropertyClockDomain: REPLY(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: REPLY(UInt32, gPresent);
        case kAudioDevicePropertyDeviceIsRunning: REPLY(UInt32, gIoUsers > 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            REPLY(UInt32, a->mScope != kAudioObjectPropertyScopeInput);
        case kAudioDevicePropertyLatency: REPLY(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 0 : kLatencyFrames);
        case kAudioDevicePropertySafetyOffset: REPLY(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 0 : kSafetyFrames);
        case kAudioDevicePropertyNominalSampleRate: REPLY(Float64, gRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            UInt32 n = 0;
            for (UInt32 i = 0; i < 2 && (n + 1) * sizeof(AudioValueRange) <= inDataSize; ++i)
                ((AudioValueRange *)outData)[n++] = (AudioValueRange){kRates[i], kRates[i]};
            *outDataSize = n * (UInt32)sizeof(AudioValueRange);
            return 0;
        }
        case kAudioDevicePropertyIsHidden: REPLY(UInt32, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: REPLY(UInt32, kZeroPeriod);
        case kAudioDevicePropertyClockIsStable: REPLY(UInt32, 1);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            ((UInt32 *)outData)[0] = 1;
            ((UInt32 *)outData)[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return 0;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 channels = 2;
            UInt32 bytes = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                    channels * sizeof(AudioChannelDescription));
            if (inDataSize < bytes) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout *l = outData;
            memset(l, 0, bytes);
            l->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            l->mNumberChannelDescriptions = channels;
            if (channels) {
                l->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                l->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            }
            *outDataSize = bytes;
            return 0;
        }
        default: return kAudioHardwareUnknownPropertyError;
        }
    case kStream: case kInStream: case kTapStream:
        switch (s) {
        case kAudioObjectPropertyBaseClass: REPLY(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: REPLY(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: REPLY(AudioObjectID, kDevice);
        case kAudioObjectPropertyName:
            if (o == kTapStream) REPLY_STR("Speaker Tap Stream Input");
            if (o == kInStream) REPLY_STR("Speaker Input");
            REPLY_STR("Speaker");
        case kAudioStreamPropertyIsActive: REPLY(UInt32, *streamActive(o));
        case kAudioStreamPropertyDirection: REPLY(UInt32, o == kStream ? 0 : 1);
        case kAudioStreamPropertyTerminalType:
            REPLY(UInt32, o == kStream ? kAudioStreamTerminalTypeSpeaker : kAudioStreamTerminalTypeUnknown);
        case kAudioStreamPropertyStartingChannel: REPLY(UInt32, o == kTapStream ? 3 : 1);
        case kAudioStreamPropertyLatency: REPLY(UInt32, 0);
        case kStreamIsTap: REPLY(UInt32, o == kTapStream);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: REPLY(AudioStreamBasicDescription, streamFormat(gRate));
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            UInt32 n = 0;
            for (UInt32 i = 0; i < 2 && (n + 1) * sizeof(AudioStreamRangedDescription) <= inDataSize; ++i)
                ((AudioStreamRangedDescription *)outData)[n++] =
                    (AudioStreamRangedDescription){streamFormat(kRates[i]), {kRates[i], kRates[i]}};
            *outDataSize = n * (UInt32)sizeof(AudioStreamRangedDescription);
            return 0;
        }
        default: return kAudioHardwareUnknownPropertyError;
        }
    case kVolume:
        switch (s) {
        case kAudioObjectPropertyBaseClass: REPLY(AudioClassID, kAudioLevelControlClassID);
        case kAudioObjectPropertyClass: REPLY(AudioClassID, kAudioVolumeControlClassID);
        case kAudioObjectPropertyOwner: REPLY(AudioObjectID, kDevice);
        case kAudioObjectPropertyName: REPLY_STR("Volume");
        case kAudioControlPropertyScope: REPLY(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: REPLY(AudioObjectPropertyElement, kAudioObjectPropertyElementMaster);
        case kAudioLevelControlPropertyScalarValue: REPLY(Float32, gVolume);
        case kAudioLevelControlPropertyDecibelValue: REPLY(Float32, toDb(gVolume));
        case kAudioLevelControlPropertyDecibelRange: REPLY(AudioValueRange, ((AudioValueRange){kMinDb, 0}));
        case kAudioLevelControlPropertyConvertScalarToDecibels:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            REPLY(Float32, toDb(*(Float32 *)outData));
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            REPLY(Float32, toScalar(*(Float32 *)outData));
        default: return kAudioHardwareUnknownPropertyError;
        }
    case kMute:
        switch (s) {
        case kAudioObjectPropertyBaseClass: REPLY(AudioClassID, kAudioBooleanControlClassID);
        case kAudioObjectPropertyClass: REPLY(AudioClassID, kAudioMuteControlClassID);
        case kAudioObjectPropertyOwner: REPLY(AudioObjectID, kDevice);
        case kAudioObjectPropertyName: REPLY_STR("Mute");
        case kAudioControlPropertyScope: REPLY(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: REPLY(AudioObjectPropertyElement, kAudioObjectPropertyElementMaster);
        case kAudioBooleanControlPropertyValue: REPLY(UInt32, gMuted);
        default: return kAudioHardwareUnknownPropertyError;
        }
    default:
        return kAudioHardwareBadObjectError;
    }
}

// Diagnostics: the first read of each (object, property, scope), with the reply's first words, so the
// guest log shows how CoreAudio's HAL and VirtualAudio see the device.
static void traceRead(AudioObjectID o, const AudioObjectPropertyAddress *a, OSStatus rc, UInt32 size,
                      const void *data) {
    static UInt64 seen[160];
    static UInt32 nSeen;
    const UInt64 key = ((UInt64)o << 56) ^ ((UInt64)a->mScope << 24) ^ a->mSelector ^ ((UInt64)a->mElement << 48);
    for (UInt32 i = 0; i < nSeen; ++i) if (seen[i] == key) return;
    if (nSeen == sizeof seen / sizeof *seen) return;
    seen[nSeen++] = key;
    char s[5] = {(char)(a->mSelector >> 24), (char)(a->mSelector >> 16), (char)(a->mSelector >> 8), (char)a->mSelector, 0};
    char sc[5] = {(char)(a->mScope >> 24), (char)(a->mScope >> 16), (char)(a->mScope >> 8), (char)a->mScope, 0};
    const UInt32 *w = data;
    UInt32 n = size / 4;
    LOG("read %u '%{public}s' '%{public}s' el %u: rc %d, %u bytes [%u %u %u %u %u]", o, s, sc, a->mElement, (int)rc,
        size, n > 0 ? w[0] : 0, n > 1 ? w[1] : 0, n > 2 ? w[2] : 0, n > 3 ? w[3] : 0, n > 4 ? w[4] : 0);
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid,
                                    const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    (void)d; (void)pid;
    if (!a || !out) return kAudioHardwareIllegalOperationError;
    if (!hasProperty(o, a)) return kAudioHardwareUnknownPropertyError;
    uint8_t scratch[512];
    UInt32 size = 0;
    pthread_mutex_lock(&gLock);
    OSStatus rc = propertyData(o, a, qs, q, sizeof scratch, &size, scratch);
    pthread_mutex_unlock(&gLock);
    *out = size;
    return rc;
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid,
                                const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                                UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)d; (void)pid;
    if (!a || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    if (!hasProperty(o, a)) return kAudioHardwareUnknownPropertyError;
    pthread_mutex_lock(&gLock);
    OSStatus rc = propertyData(o, a, qs, q, inDataSize, outDataSize, outData);
    traceRead(o, a, rc, *outDataSize, outData);
    pthread_mutex_unlock(&gLock);
    return rc;
}

static void notifyVolume(void) {
    if (!gHost) return;
    AudioObjectPropertyAddress changed[] = {
        {kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster},
        {kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster},
    };
    AudioObjectPropertyAddress device[] = {
        {kDeviceVolumeScalar, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMaster},
        {kDeviceVolumeDecibels, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMaster},
        {kDeviceMute, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMaster},
    };
    gHost->PropertiesChanged(gHost, kVolume, 2, changed);
    gHost->PropertiesChanged(gHost, kDevice, 3, device);
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid,
                                const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                                UInt32 inDataSize, const void *inData) {
    (void)d; (void)pid; (void)qs; (void)q;
    if (!a || !inData) return kAudioHardwareIllegalOperationError;
    UInt32 s = a->mSelector;
    bool volume = false;
    Float64 rate = 0;
    {
        static atomic_uint sets;
        if (atomic_fetch_add(&sets, 1) < 120) {
            char n[5] = {(char)(s >> 24), (char)(s >> 16), (char)(s >> 8), (char)s, 0};
            char sc[5] = {(char)(a->mScope >> 24), (char)(a->mScope >> 16), (char)(a->mScope >> 8), (char)a->mScope, 0};
            LOG("set %u '%{public}s' '%{public}s' %u bytes [%u]", o, n, sc, inDataSize,
                inDataSize >= 4 ? *(const UInt32 *)inData : 0);
        }
    }
    pthread_mutex_lock(&gLock);
    OSStatus rc = 0;
    if ((o == kVolume && s == kAudioLevelControlPropertyScalarValue) || (o == kDevice && s == kDeviceVolumeScalar)) {
        if (inDataSize < sizeof(Float32)) rc = kAudioHardwareBadPropertySizeError;
        else { Float32 v = *(const Float32 *)inData; gVolume = v < 0 ? 0 : v > 1 ? 1 : v; volume = true; }
    } else if ((o == kVolume && s == kAudioLevelControlPropertyDecibelValue) || (o == kDevice && s == kDeviceVolumeDecibels)) {
        if (inDataSize < sizeof(Float32)) rc = kAudioHardwareBadPropertySizeError;
        else { gVolume = toScalar(*(const Float32 *)inData); volume = true; }
    } else if ((o == kMute && s == kAudioBooleanControlPropertyValue) || (o == kDevice && s == kDeviceMute)) {
        if (inDataSize < sizeof(UInt32)) rc = kAudioHardwareBadPropertySizeError;
        else { gMuted = *(const UInt32 *)inData != 0; volume = true; }
    } else if (isStream(o) && s == kAudioStreamPropertyIsActive) {
        // The host turns streams it does not use off (and back on); nothing else to do here.
        if (inDataSize < sizeof(UInt32)) rc = kAudioHardwareBadPropertySizeError;
        else *streamActive(o) = *(const UInt32 *)inData != 0;
    } else if (o == kDevice && s == kDeviceTapEnable) {
        if (inDataSize < sizeof(UInt32)) rc = kAudioHardwareBadPropertySizeError;
        else gTapEnabled = *(const UInt32 *)inData;
    } else if (o == kDevice && s == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64)) rc = kAudioHardwareBadPropertySizeError;
        else if (!validRate(*(const Float64 *)inData)) rc = kAudioHardwareIllegalOperationError;
        else rate = *(const Float64 *)inData;
    } else if (isStream(o) && (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat)) {
        // Only the rate can change (the formats differ in nothing else); it is the device's.
        if (inDataSize < sizeof(AudioStreamBasicDescription)) rc = kAudioHardwareBadPropertySizeError;
        else if (!validRate(((const AudioStreamBasicDescription *)inData)->mSampleRate)) rc = kAudioDeviceUnsupportedFormatError;
        else rate = ((const AudioStreamBasicDescription *)inData)->mSampleRate;
    } else {
        rc = kAudioHardwareUnknownPropertyError;
        char name[5] = {(char)(s >> 24), (char)(s >> 16), (char)(s >> 8), (char)s, 0};
        LOG("set of unknown property '%{public}s' on object %u", name, o);
    }
    bool change = rate && rate != gRate;
    pthread_mutex_unlock(&gLock);
    if (volume) notifyVolume();
    // The host calls PerformDeviceConfigurationChange when IO allows, then rereads the formats.
    if (change && gHost) gHost->RequestDeviceConfigurationChange(gHost, kDevice, (UInt64)rate, NULL);
    return rc;
}

// ---- IO -----------------------------------------------------------------------------------------
static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    (void)d; (void)client;
    if (o != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (!gIoUsers++) {
        gOrigin = mach_absolute_time();
        ++gSeed;
        gPos = 0;
        gPrev[0] = gPrev[1] = 0;
        gPcmFrames = 0;
        gWritten = 0;
    }
    UInt32 users = gIoUsers;
    pthread_mutex_unlock(&gLock);
    LOG("StartIO client %u, %u users, %.0f Hz", client, users, gRate);
    return 0;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    (void)d;
    if (o != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (gIoUsers) --gIoUsers;
    UInt32 users = gIoUsers;
    pthread_mutex_unlock(&gLock);
    LOG("StopIO client %u, %u users, %llu frames handed over", client, users, gWritten);
    return 0;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client,
                                 Float64 *sample, UInt64 *host, UInt64 *seed) {
    (void)d; (void)client;
    if (o != kDevice || !sample || !host || !seed) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gLock);
    uint64_t now = mach_absolute_time(), elapsed = now > gOrigin ? now - gOrigin : 0;
    uint64_t period = (uint64_t)(elapsed / (gTicksPerFrame * kZeroPeriod));
    *sample = (Float64)(period * kZeroPeriod);
    *host = gOrigin + (uint64_t)(*sample * gTicksPerFrame);
    *seed = gSeed;
    pthread_mutex_unlock(&gLock);
    return 0;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client, UInt32 op,
                                  Boolean *will, Boolean *inPlace) {
    (void)d; (void)client;
    if (o != kDevice || !will || !inPlace) return kAudioHardwareIllegalOperationError;
    *will = op == kAudioServerPlugInIOOperationWriteMix || op == kAudioServerPlugInIOOperationReadInput;
    *inPlace = true;
    return 0;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, UInt32 op, UInt32 n,
                                 const AudioServerPlugInIOCycleInfo *i) {
    (void)d; (void)o; (void)c; (void)op; (void)n; (void)i; return 0;
}

static inline int16_t toS16(float v) {
    v *= 32767.0f;
    return (int16_t)(v > 32767.0f ? 32767 : v < -32768.0f ? -32768 : lrintf(v));
}

static void flushPcm(void) {
    if (!gPcmFrames) return;
    uint64_t taken = hcall(HCALL_AUDIO_WRITE, (uint64_t)(uintptr_t)gPcm, (uint64_t)gPcmFrames * 4, NULL);
    if (!gWritten || taken != (uint64_t)gPcmFrames * 4)
        LOG("handed over %u frames: %lld", gPcmFrames, (long long)taken);
    gWritten += gPcmFrames;
    gPcmFrames = 0;
}

// The mix at gRate, converted to kOutRate by linear interpolation and handed over in hypercalls of
// up to 4096 frames. Input frame k sits at position k + 1 past the previous call's last frame.
static void writeMix(const float *in, UInt32 frames) {
    const double step = gRate / kOutRate;
    const float g = gain();
    double pos = gPos;
    while (pos < frames) {
        UInt32 i = (UInt32)pos;
        float f = (float)(pos - i);
        const float *a = i ? in + (i - 1) * 2 : gPrev, *b = in + i * 2;
        gPcm[gPcmFrames * 2] = toS16((a[0] + (b[0] - a[0]) * f) * g);
        gPcm[gPcmFrames * 2 + 1] = toS16((a[1] + (b[1] - a[1]) * f) * g);
        if (++gPcmFrames == 4096) flushPcm();
        pos += step;
    }
    gPos = pos - frames;
    if (frames) { gPrev[0] = in[(frames - 1) * 2]; gPrev[1] = in[(frames - 1) * 2 + 1]; }
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, AudioObjectID stream, UInt32 client,
                              UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *main, void *secondary) {
    (void)d; (void)client; (void)info; (void)secondary;
    if (o != kDevice || !main) return 0;
    if (op == kAudioServerPlugInIOOperationReadInput && (stream == kInStream || stream == kTapStream)) {
        memset(main, 0, (size_t)frames * 2 * sizeof(float));   // nothing to sense: silence
    } else if (op == kAudioServerPlugInIOOperationWriteMix && stream == kStream) {
        // The IO thread is the only user of gPcm and the resampler.
        writeMix(main, frames);
        flushPcm();
    }
    return 0;
}

static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, UInt32 op, UInt32 n,
                               const AudioServerPlugInIOCycleInfo *i) {
    return BeginIOOperation(d, o, c, op, n, i);
}

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient,
    RemoveDeviceClient, PerformDeviceConfigurationChange, AbortDeviceConfigurationChange, HasProperty,
    IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData, StartIO, StopIO,
    GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation,
};

// The factory the bundle's Info.plist names (the build sets it to that of the bundle it replaces).
#ifndef IOSEMUL_FACTORY
#define IOSEMUL_FACTORY IOSEmulAudio_Create
#endif
__attribute__((visibility("default"))) void *IOSEMUL_FACTORY(CFAllocatorRef allocator, CFUUIDRef type) {
    (void)allocator;
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    pthread_mutex_lock(&gLock);
    if (!gTicksPerFrame) {
        setRate(gRate);
        gOrigin = mach_absolute_time();
        // Outside the emulator the plug-in publishes no device, so it can never take the route.
        gPresent = emulatorPresent();
        gLog = os_log_create("com.iosemul.audio", "plugin");
        LOG("loaded, emulator %{public}s", gPresent ? "present" : "absent");
    }
    pthread_mutex_unlock(&gLock);
    return &gInterfacePtr;
}
