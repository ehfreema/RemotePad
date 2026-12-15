// RemotePadMic.c - AudioServerPlugIn publishing one virtual input device, "Siri Remote"
// (mono, float32, 48 kHz), whose samples come from a POSIX shared-memory ring written by
// RemotePad (see vmic_shared.h). Outputs silence whenever no audio is queued.
//
// Structure and the clock model follow Apple's "Creating an Audio Server Driver Plug-in"
// sample (NullAudio.c), which is distributed under this license:
//
//   Copyright (c) 2024 Apple Inc.
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this
//   software and associated documentation files (the "Software"), to deal in the Software
//   without restriction, including without limitation the rights to use, copy, modify, merge,
//   publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons
//   to whom the Software is furnished to do so, subject to the following conditions:
//   The above copyright notice and this permission notice shall be included in all copies or
//   substantial portions of the Software.
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
//   INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
//   PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
//   FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
//   OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
//   DEALINGS IN THE SOFTWARE.
//
// SPDX-License-Identifier: MIT

#include <CoreAudio/AudioServerPlugIn.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <pthread.h>
#include <errno.h>
#include <stddef.h>
#include "vmic_shared.h"

#define kDeviceUID        "local.remotepad.vmic.device"
#define kDeviceModelUID   "local.remotepad.vmic.model"
#define kDeviceName       "Siri Remote"
#define kManufacturer     "RemotePad"
#define kStatusSelector   'rpSt'   // custom property: CFDictionary with ring/reader state

enum { kObjectID_PlugIn = kAudioObjectPlugInObject, kObjectID_Device = 2, kObjectID_Stream = 3 };
static const Float64 kSampleRate = VMIC_SAMPLE_RATE;
static const UInt32 kZeroTimeStampPeriod = 16384;  // >= 10923 per AudioServerPlugIn.h

// ------------------------------------------------------------------------------------------------
// State
// ------------------------------------------------------------------------------------------------
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gClockMutex = PTHREAD_MUTEX_INITIALIZER;  // zero-time-stamp anchor (as NullAudio's gDevice_IOMutex)
static UInt32 gRefCount = 0;
static AudioServerPlugInHostRef gHost = NULL;
static os_log_t gLog;

static UInt64 gIOClients = 0;
static Float64 gHostTicksPerFrame = 0;
static UInt64 gNumberTimeStamps = 0;
static UInt64 gAnchorHostTime = 0;
static bool gStreamIsActive = true;

static VMicRing *gRing = NULL;          // published with release; read by the IO thread
static int gLastMapErrno = 0;
static dispatch_queue_t gQueue;
static dispatch_source_t gRetryTimer;

// IO-thread-only state
static VMicReader gReader;
static const VMicRing *gReaderRing = NULL;
static Float64 gNextSampleTime = -1;

// ------------------------------------------------------------------------------------------------
// Ring mapping (never called on the IO thread)
// ------------------------------------------------------------------------------------------------
static VMicRing *MapRing(void) {
    int fd = shm_open(VMIC_SHM_NAME, O_RDONLY);
    if (fd < 0) { gLastMapErrno = errno; return NULL; }
    struct stat st;
    VMicRing *r = NULL;
    if (fstat(fd, &st) == 0 && (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 && vmic_size_ok(st.st_size)) {
        void *p = mmap(NULL, VMIC_TOTAL_SIZE, PROT_READ, MAP_SHARED, fd, 0);
        if (p != MAP_FAILED) {
            if (vmic_header_ok((const VMicRing *)p, st.st_size)) r = (VMicRing *)p;
            else munmap(p, VMIC_TOTAL_SIZE);
        }
        gLastMapErrno = r ? 0 : EINVAL;
    } else {
        gLastMapErrno = EPERM;
    }
    close(fd);
    return r;
}

static void StopRetryTimer(void) {
    if (gRetryTimer) { dispatch_source_cancel(gRetryTimer); dispatch_release(gRetryTimer); gRetryTimer = NULL; }
}

// While IO runs without a ring (producer not started yet), poll once a second.
static void StartRetryTimer(void) {
    if (gRetryTimer) return;
    gRetryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    dispatch_source_set_timer(gRetryTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(gRetryTimer, ^{
        pthread_mutex_lock(&gStateMutex);
        if (gIOClients == 0 || __atomic_load_n(&gRing, __ATOMIC_ACQUIRE) != NULL) StopRetryTimer();
        else {
            VMicRing *r = MapRing();
            if (r) { __atomic_store_n(&gRing, r, __ATOMIC_RELEASE); StopRetryTimer(); os_log(gLog, "ring mapped (late)"); }
        }
        pthread_mutex_unlock(&gStateMutex);
    });
    dispatch_resume(gRetryTimer);
}

// ------------------------------------------------------------------------------------------------
// Interface
// ------------------------------------------------------------------------------------------------
static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG AddRef(void *inDriver);
static ULONG Release(void *inDriver);
static OSStatus Initialize(AudioServerPlugInDriverRef, AudioServerPlugInHostRef);
static OSStatus CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *);
static OSStatus DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID);
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static Boolean HasProperty(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
static OSStatus GetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
static OSStatus SetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
static OSStatus StartIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus StopIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64 *, UInt64 *, UInt64 *);
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean *, Boolean *);
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);
static OSStatus DoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *, void *, void *);
static OSStatus EndIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient,
    RemoveDeviceClient, PerformDeviceConfigurationChange, AbortDeviceConfigurationChange, HasProperty,
    IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData, StartIO, StopIO,
    GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

// Factory named in Info.plist (CFPlugInFactories).
__attribute__((visibility("default"))) void *RemotePadMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    return CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID) ? gDriverRef : NULL;
}

static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!outInterface) return kAudioHardwareIllegalOperationError;
    CFUUIDRef u = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (!u) return kAudioHardwareIllegalOperationError;
    HRESULT res = E_NOINTERFACE;
    if (CFEqual(u, IUnknownUUID) || CFEqual(u, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gStateMutex); ++gRefCount; pthread_mutex_unlock(&gStateMutex);
        *outInterface = gDriverRef;
        res = 0;
    }
    CFRelease(u);
    return res;
}
static ULONG AddRef(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex); if (gRefCount < UINT32_MAX) ++gRefCount; ULONG n = gRefCount; pthread_mutex_unlock(&gStateMutex);
    return n;
}
static ULONG Release(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex); if (gRefCount > 0) --gRefCount; ULONG n = gRefCount; pthread_mutex_unlock(&gStateMutex);
    return n;
}

static OSStatus Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;
    gLog = os_log_create("local.remotepad.vmic", "driver");
    gQueue = dispatch_queue_create("local.remotepad.vmic", DISPATCH_QUEUE_SERIAL);
    struct mach_timebase_info tb;
    mach_timebase_info(&tb);
    gHostTicksPerFrame = ((Float64)tb.denom / (Float64)tb.numer) * 1e9 / kSampleRate;
    os_log(gLog, "initialized");
    return 0;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *ci, AudioObjectID *out) {
    (void)d; (void)desc; (void)ci; (void)out; return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID dev) { (void)d; (void)dev; return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo *ci) {
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    (void)ci; return 0;
}
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo *ci) {
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    (void)ci; return 0;
}
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 a, void *i) { (void)d; (void)dev; (void)a; (void)i; return 0; }
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 a, void *i) { (void)d; (void)dev; (void)a; (void)i; return 0; }

// ------------------------------------------------------------------------------------------------
// Properties. One routine answers size (out == NULL) and data; HasProperty asks it for the size.
// ------------------------------------------------------------------------------------------------
#define RETURN_VALUE(T, v) do { \
        if (out) { if (inSize < sizeof(T)) return kAudioHardwareBadPropertySizeError; *(T *)out = (v); } \
        *outSize = sizeof(T); return 0; } while (0)
#define RETURN_IDS(...) do { \
        const AudioObjectID ids_[] = { __VA_ARGS__ }; \
        UInt32 n_ = (UInt32)(sizeof(ids_) / sizeof(ids_[0])); \
        if (out) { UInt32 cap_ = inSize / sizeof(AudioObjectID); if (n_ > cap_) n_ = cap_; memcpy(out, ids_, n_ * sizeof(AudioObjectID)); } \
        *outSize = n_ * sizeof(AudioObjectID); return 0; } while (0)
#define RETURN_EMPTY() do { *outSize = 0; return 0; } while (0)

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = sizeof(Float32);
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = sizeof(Float32);
    f.mChannelsPerFrame = 1;
    f.mBitsPerChannel = 32;
    return f;
}

static CFDictionaryRef CopyStatus(void) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const VMicRing *r = __atomic_load_n(&gRing, __ATOMIC_ACQUIRE);
    SInt64 v[8] = {
        r ? 1 : 0,
        r ? (SInt64)vmic_load(&r->writeFrame) : 0,
        (SInt64)__atomic_load_n(&gReader.readFrame, __ATOMIC_RELAXED),
        r ? (SInt64)vmic_load(&r->sessionActive) : 0,
        (SInt64)__atomic_load_n(&gReader.underruns, __ATOMIC_RELAXED),
        (SInt64)__atomic_load_n(&gReader.overruns, __ATOMIC_RELAXED),
        (SInt64)gIOClients,
        (SInt64)gLastMapErrno,
    };
    const CFStringRef k[8] = { CFSTR("mapped"), CFSTR("writeFrame"), CFSTR("readFrame"), CFSTR("sessionActive"),
                               CFSTR("underruns"), CFSTR("overruns"), CFSTR("ioClients"), CFSTR("mapErrno") };
    for (int i = 0; i < 8; i++) {
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt64Type, &v[i]);
        CFDictionarySetValue(d, k[i], n);
        CFRelease(n);
    }
    return d;
}

static OSStatus Prop(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 qSize, const void *q,
                     UInt32 inSize, UInt32 *outSize, void *out) {
    const AudioObjectPropertyScope scope = a->mScope;
    if (obj == kObjectID_PlugIn) {
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass:    RETURN_VALUE(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass:        RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
            case kAudioObjectPropertyOwner:        RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
            case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, CFSTR(kManufacturer));
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:   RETURN_IDS(kObjectID_Device);
            case kAudioPlugInPropertyBoxList:      RETURN_EMPTY();
            case kAudioPlugInPropertyTranslateUIDToBox: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                AudioObjectID id = kAudioObjectUnknown;
                if (out) {
                    if (qSize != sizeof(CFStringRef) || !q) return kAudioHardwareBadPropertySizeError;
                    CFStringRef uid = *(const CFStringRef *)q;
                    if (uid && CFStringCompare(uid, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo) id = kObjectID_Device;
                }
                RETURN_VALUE(AudioObjectID, id);
            }
            case kAudioPlugInPropertyResourceBundle: RETURN_VALUE(CFStringRef, CFSTR(""));
        }
    } else if (obj == kObjectID_Device) {
        const bool outputScope = scope == kAudioObjectPropertyScopeOutput;
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass:    RETURN_VALUE(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass:        RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
            case kAudioObjectPropertyOwner:        RETURN_VALUE(AudioObjectID, kObjectID_PlugIn);
            case kAudioObjectPropertyName:         RETURN_VALUE(CFStringRef, CFSTR(kDeviceName));
            case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, CFSTR(kManufacturer));
            case kAudioDevicePropertyDeviceUID:    RETURN_VALUE(CFStringRef, CFSTR(kDeviceUID));
            case kAudioDevicePropertyModelUID:     RETURN_VALUE(CFStringRef, CFSTR(kDeviceModelUID));
            case kAudioDevicePropertyTransportType: RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: RETURN_IDS(kObjectID_Device);
            case kAudioDevicePropertyClockDomain:  RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertyDeviceIsAlive: RETURN_VALUE(UInt32, 1);
            case kAudioDevicePropertyDeviceIsRunning: RETURN_VALUE(UInt32, gIOClients > 0 ? 1 : 0);
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: RETURN_VALUE(UInt32, scope == kAudioObjectPropertyScopeInput ? 1 : 0);
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertyLatency:      RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertySafetyOffset: RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertyNominalSampleRate: RETURN_VALUE(Float64, kSampleRate);
            case kAudioDevicePropertyIsHidden:     RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: RETURN_VALUE(UInt32, kZeroTimeStampPeriod);
            case kAudioDevicePropertyClockIsStable: RETURN_VALUE(UInt32, 1);
            case kAudioObjectPropertyControlList:  RETURN_EMPTY();
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                if (outputScope) RETURN_EMPTY();
                RETURN_IDS(kObjectID_Stream);
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                AudioValueRange r = { kSampleRate, kSampleRate };
                RETURN_VALUE(AudioValueRange, r);
            }
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                if (out) { if (inSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError; ((UInt32 *)out)[0] = 1; ((UInt32 *)out)[1] = 1; }
                *outSize = 2 * sizeof(UInt32); return 0;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                if (outputScope) return kAudioHardwareUnknownPropertyError;
                AudioChannelLayout l = {0};
                l.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                l.mNumberChannelDescriptions = 1;
                l.mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
                RETURN_VALUE(AudioChannelLayout, l);
            }
            case kAudioObjectPropertyCustomPropertyInfoList: {
                AudioServerPlugInCustomPropertyInfo i = { kStatusSelector, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                                                          kAudioServerPlugInCustomPropertyDataTypeNone };
                RETURN_VALUE(AudioServerPlugInCustomPropertyInfo, i);
            }
            case kStatusSelector: {
                if (out && inSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                if (out) *(CFPropertyListRef *)out = CopyStatus();  // caller releases
                *outSize = sizeof(CFPropertyListRef); return 0;
            }
        }
    } else if (obj == kObjectID_Stream) {
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass:    RETURN_VALUE(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass:        RETURN_VALUE(AudioClassID, kAudioStreamClassID);
            case kAudioObjectPropertyOwner:        RETURN_VALUE(AudioObjectID, kObjectID_Device);
            case kAudioObjectPropertyOwnedObjects: RETURN_EMPTY();
            case kAudioStreamPropertyIsActive:     RETURN_VALUE(UInt32, gStreamIsActive ? 1 : 0);
            case kAudioStreamPropertyDirection:    RETURN_VALUE(UInt32, 1);  // 1 = input
            case kAudioStreamPropertyTerminalType: RETURN_VALUE(UInt32, kAudioStreamTerminalTypeMicrophone);
            case kAudioStreamPropertyStartingChannel: RETURN_VALUE(UInt32, 1);
            case kAudioStreamPropertyLatency:      RETURN_VALUE(UInt32, 0);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat: RETURN_VALUE(AudioStreamBasicDescription, StreamFormat());
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                AudioStreamRangedDescription r = { StreamFormat(), { kSampleRate, kSampleRate } };
                RETURN_VALUE(AudioStreamRangedDescription, r);
            }
        }
    } else {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareUnknownPropertyError;
}

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)pid;
    if (d != gDriverRef || !a) return false;
    UInt32 size = 0;
    return Prop(obj, a, 0, NULL, 0, &size, NULL) == 0;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *outIsSettable) {
    (void)pid;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    if (!a || !outIsSettable) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus err = Prop(obj, a, 0, NULL, 0, &size, NULL);
    if (err) return err;
    *outIsSettable = obj == kObjectID_Stream && (a->mSelector == kAudioStreamPropertyIsActive ||
                                                 a->mSelector == kAudioStreamPropertyVirtualFormat ||
                                                 a->mSelector == kAudioStreamPropertyPhysicalFormat);
    return 0;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                    UInt32 qSize, const void *q, UInt32 *outDataSize) {
    (void)pid;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    if (!a || !outDataSize) return kAudioHardwareIllegalOperationError;
    return Prop(obj, a, qSize, q, 0, outDataSize, NULL);
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                UInt32 qSize, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)pid;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    if (!a || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    return Prop(obj, a, qSize, q, inDataSize, outDataSize, outData);
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                UInt32 qSize, const void *q, UInt32 inDataSize, const void *inData) {
    (void)pid; (void)qSize; (void)q;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    if (!a || !inData) return kAudioHardwareIllegalOperationError;
    if (obj != kObjectID_Stream) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
        case kAudioStreamPropertyIsActive: {
            if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            bool v = *(const UInt32 *)inData != 0;
            if (v != gStreamIsActive) {
                gStreamIsActive = v;
                AudioObjectPropertyAddress c = { kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                gHost->PropertiesChanged(gHost, kObjectID_Stream, 1, &c);
            }
            return 0;
        }
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            // Single fixed format: accept only a no-op set.
            if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription *f = inData;
            AudioStreamBasicDescription mine = StreamFormat();
            if (f->mFormatID != mine.mFormatID || f->mSampleRate != mine.mSampleRate || f->mChannelsPerFrame != 1 ||
                f->mBitsPerChannel != 32 || !(f->mFormatFlags & kAudioFormatFlagIsFloat)) return kAudioDeviceUnsupportedFormatError;
            return 0;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

// ------------------------------------------------------------------------------------------------
// IO
// ------------------------------------------------------------------------------------------------
static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    OSStatus res = 0;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClients == UINT64_MAX) res = kAudioHardwareIllegalOperationError;
    else if (gIOClients++ == 0) {
        // IO is stopped, so the IO thread cannot be touching the old mapping: always remap, which
        // also picks up a segment the producer recreated since last time.
        VMicRing *old = __atomic_load_n(&gRing, __ATOMIC_ACQUIRE);
        if (old) munmap(old, VMIC_TOTAL_SIZE);
        VMicRing *r = MapRing();
        __atomic_store_n(&gRing, r, __ATOMIC_RELEASE);
        gReaderRing = NULL;  // forces a reader reset on the first cycle
        gNextSampleTime = -1;
        pthread_mutex_lock(&gClockMutex);
        gNumberTimeStamps = 0;
        gAnchorHostTime = mach_absolute_time();
        pthread_mutex_unlock(&gClockMutex);
        if (!r) { os_log(gLog, "StartIO: ring unavailable (errno %d), emitting silence", gLastMapErrno); StartRetryTimer(); }
    }
    pthread_mutex_unlock(&gStateMutex);
    return res;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    OSStatus res = 0;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClients == 0) res = kAudioHardwareIllegalOperationError;
    else if (--gIOClients == 0) StopRetryTimer();
    pthread_mutex_unlock(&gStateMutex);
    return res;
}

// Clock: the device free-runs on the host clock at exactly kSampleRate (as NullAudio does). The
// producer's clock (the remote) is absorbed by the ring's jitter buffer; over one utterance the
// drift is negligible, and underrun/overrun handling re-syncs if it ever matters.
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gClockMutex);
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 next = gAnchorHostTime + (UInt64)((Float64)(gNumberTimeStamps + 1) * ticksPerPeriod);
    if (next <= now) ++gNumberTimeStamps;
    *outSampleTime = (Float64)(gNumberTimeStamps * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)gNumberTimeStamps * ticksPerPeriod);
    *outSeed = 1;
    pthread_mutex_unlock(&gClockMutex);
    return 0;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean *outWillDo, Boolean *outInPlace) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (outWillDo) *outWillDo = op == kAudioServerPlugInIOOperationReadInput;
    if (outInPlace) *outInPlace = true;
    return 0;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *i) {
    (void)c; (void)op; (void)n; (void)i;
    return (d != gDriverRef || dev != kObjectID_Device) ? kAudioHardwareBadObjectError : 0;
}
static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *i) {
    (void)c; (void)op; (void)n; (void)i;
    return (d != gDriverRef || dev != kObjectID_Device) ? kAudioHardwareBadObjectError : 0;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op,
                              UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *mainBuf, void *secondaryBuf) {
    (void)client; (void)secondaryBuf;
    if (d != gDriverRef || dev != kObjectID_Device || stream != kObjectID_Stream) return kAudioHardwareBadObjectError;
    if (op != kAudioServerPlugInIOOperationReadInput) return 0;

    const VMicRing *r = __atomic_load_n(&gRing, __ATOMIC_ACQUIRE);
    if (r != gReaderRing) { vmic_reader_reset(&gReader, r); gReaderRing = r; }

    // If the HAL skipped ahead (overload), skip the same amount of audio to stay in step.
    Float64 st = cycle ? cycle->mInputTime.mSampleTime : -1;
    if (gNextSampleTime >= 0 && st > gNextSampleTime && gReader.playing) gReader.readFrame += (uint64_t)(st - gNextSampleTime);
    gNextSampleTime = st >= 0 ? st + frames : -1;

    vmic_read(&gReader, r, (float *)mainBuf, frames);
    return 0;
}
