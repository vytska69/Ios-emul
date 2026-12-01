// IOSEmulAudio: a CoreAudio HAL plug-in (AudioServerPlugIn) for the emulated iPhone.
//
// The emulated codec path (MCA + DMA) needs iOS to fill each hardware block in real time, which an
// emulated CPU often cannot. This plug-in is a speaker device of its own: iOS's audio server mixes
// into it, and each mixed buffer goes straight to the emulator with the IOSEmul hypercall
// (HINT #127, IOS_HCALL_AUDIO_WRITE, qemu/patches/inferno/0146), where the app plays it. Nothing
// in the guest waits on hardware timing.
//
// The object and property layout follows Apple's NullAudio sample and the UniXNU-picasso HAL
// plug-in (hal/PicassoAudioPlugIn.c, BSD-2-Clause-Patent), whose device UID "Speaker" is what
// VirtualAudio routes the built-in speaker to.
//
// Built by scripts/build-guest-audio.sh; the installer puts it in
// /System/Library/Audio/Plug-Ins/HAL/IOSEmulAudio.driver and adds its CDHash to the trust cache.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

enum { kPlugIn = kAudioObjectPlugInObject, kDevice = 2, kStream = 3, kVolume = 4, kMute = 5 };
// Legacy device-level aliases (CoreAudio/AudioHardware.h) that VirtualAudio's port controls read.
enum { kDeviceVolumeScalar = 'volm', kDeviceVolumeDecibels = 'vold', kDeviceVolumeRangeDecibels = 'vdb#',
       kDeviceMute = 'mute' };

#define kDeviceUID "Speaker"
#define kModelUID "IOSEmulAudioModel"
static const Float64 kRate = 44100;          // the app's ring and player expect 44.1 kHz S16 stereo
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
static Float32 gVolume = 1.0f;
static bool gMuted;
static int16_t gPcm[4096 * 2];               // one hypercall's worth (16 KiB)

static Float32 toDb(Float32 v) { v = v < 0 ? 0 : v > 1 ? 1 : v; return kMinDb * (1 - v) * (1 - v); }
static Float32 toScalar(Float32 d) { return d <= kMinDb ? 0 : d >= 0 ? 1 : 1 - sqrtf(d / kMinDb); }
static Float32 gain(void) { return gMuted || gVolume <= 0 ? 0 : powf(10, toDb(gVolume) / 20); }

static AudioStreamBasicDescription streamFormat(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = kRate;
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
static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host) {
    (void)d;
    gHost = host;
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
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 a, void *i) {
    (void)d; (void)o; (void)a; (void)i; return 0;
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
        return o >= kPlugIn && o <= kMute;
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
    case kStream:
        switch (s) {
        case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection: case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel: case kAudioStreamPropertyLatency: case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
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
           (o == kStream && (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat)) ||
           (o == kDevice && s == kAudioDevicePropertyNominalSampleRate);
    return 0;
}

static UInt32 ownedObjects(AudioObjectID o, AudioObjectPropertyScope scope, AudioObjectID *list) {
    UInt32 n = 0;
    if (o == kPlugIn) list[n++] = kDevice;
    else if (o == kDevice && scope != kAudioObjectPropertyScopeInput) {
        list[n++] = kStream; list[n++] = kVolume; list[n++] = kMute;
    }
    return n;
}

static OSStatus propertyData(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                             UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    const UInt32 s = a->mSelector;
    if (s == kAudioObjectPropertyOwnedObjects || (o == kDevice && (s == kAudioDevicePropertyStreams ||
                                                                   s == kAudioObjectPropertyControlList))) {
        AudioObjectID list[4];
        UInt32 n = ownedObjects(o, a->mScope, list), out = 0;
        for (UInt32 i = 0; i < n; ++i) {
            if (s == kAudioDevicePropertyStreams && list[i] != kStream) continue;
            if (s == kAudioObjectPropertyControlList && list[i] == kStream) continue;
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
        case kAudioDevicePropertyNominalSampleRate: REPLY(Float64, kRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: REPLY(AudioValueRange, ((AudioValueRange){kRate, kRate}));
        case kAudioDevicePropertyIsHidden: REPLY(UInt32, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: REPLY(UInt32, kZeroPeriod);
        case kAudioDevicePropertyClockIsStable: REPLY(UInt32, 1);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            bool input = a->mScope == kAudioObjectPropertyScopeInput;
            ((UInt32 *)outData)[0] = input ? 0 : 1;
            ((UInt32 *)outData)[1] = input ? 0 : 2;
            *outDataSize = 2 * sizeof(UInt32);
            return 0;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 channels = a->mScope == kAudioObjectPropertyScopeInput ? 0 : 2;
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
    case kStream:
        switch (s) {
        case kAudioObjectPropertyBaseClass: REPLY(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: REPLY(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: REPLY(AudioObjectID, kDevice);
        case kAudioObjectPropertyName: REPLY_STR("Speaker");
        case kAudioStreamPropertyIsActive: REPLY(UInt32, 1);
        case kAudioStreamPropertyDirection: REPLY(UInt32, 0);
        case kAudioStreamPropertyTerminalType: REPLY(UInt32, kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: REPLY(UInt32, 1);
        case kAudioStreamPropertyLatency: REPLY(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: REPLY(AudioStreamBasicDescription, streamFormat());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            REPLY(AudioStreamRangedDescription, ((AudioStreamRangedDescription){streamFormat(), {kRate, kRate}}));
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

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid,
                                    const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    (void)d; (void)pid;
    if (!a || !out) return kAudioHardwareIllegalOperationError;
    if (!hasProperty(o, a)) return kAudioHardwareUnknownPropertyError;
    uint8_t scratch[256];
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
    } else if ((o == kStream && (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat)) ||
               (o == kDevice && s == kAudioDevicePropertyNominalSampleRate)) {
        rc = 0;   // the one format there is; accepted as is
    } else {
        rc = kAudioHardwareUnknownPropertyError;
    }
    pthread_mutex_unlock(&gLock);
    if (volume) notifyVolume();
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
    }
    pthread_mutex_unlock(&gLock);
    return 0;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    (void)d; (void)client;
    if (o != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (gIoUsers) --gIoUsers;
    pthread_mutex_unlock(&gLock);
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
    *will = op == kAudioServerPlugInIOOperationWriteMix;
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

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, AudioObjectID stream, UInt32 client,
                              UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *main, void *secondary) {
    (void)d; (void)client; (void)info; (void)secondary;
    if (o != kDevice || stream != kStream || op != kAudioServerPlugInIOOperationWriteMix || !main) return 0;
    const float *in = main;
    float g = gain();
    // The IO thread is the only writer of gPcm; one hypercall per 4096 frames.
    while (frames) {
        UInt32 n = frames > 4096 ? 4096 : frames;
        for (UInt32 i = 0; i < n * 2; ++i) gPcm[i] = toS16(in[i] * g);
        hcall(HCALL_AUDIO_WRITE, (uint64_t)(uintptr_t)gPcm, (uint64_t)n * 4, NULL);
        in += n * 2;
        frames -= n;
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
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        gTicksPerFrame = 1e9 / kRate * tb.denom / tb.numer;
        gOrigin = mach_absolute_time();
        // Outside the emulator the plug-in publishes no device, so it can never take the route.
        gPresent = emulatorPresent();
    }
    pthread_mutex_unlock(&gLock);
    return &gInterfacePtr;
}
