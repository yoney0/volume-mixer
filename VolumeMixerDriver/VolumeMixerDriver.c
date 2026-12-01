// 앱별 볼륨을 처리하는 가상 출력 장치 드라이버(Audio Server Plug-in).
//
// 앱들이 이 장치로 소리를 내면 앱별로 음량을 적용한 뒤 하나로 합쳐 링 버퍼에 저장한다.
// 볼륨 믹서 앱은 사용자 지정 속성으로 합쳐진 소리를 받아 실제 출력 장치로 내보낸다.
// 입력 스트림을 쓰지 않으므로 마이크나 시스템 오디오 녹음 권한을 사용하지 않는다.
// 그래서 소리를 읽을 수 있는 프로세스를 직접 제한한다.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// MARK: - 상수

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_StreamOutput = 3,
    kObjectID_VolumeOutput = 4,
    kObjectID_MuteOutput = 5,
};

/// 합쳐진 소리를 읽는다. 값은 CFData(앞 8바이트: 시작 샘플 시각 Float64, 이후: 인터리브 float).
#define kVMPropertyPull 'vmpl'
/// 앱별 음량을 정한다. 값은 CFDictionary(키: 번들 ID 또는 "pid:번호", 값: 배율).
#define kVMPropertyGains 'vmgn'
/// 진단 문자열을 읽는다.
#define kVMPropertyStatus 'vmst'
/// 볼륨과 음소거를 드라이버에서 직접 적용할지 정한다. 값은 CFNumber(비트 플래그).
/// 실제 출력 장치에 하드웨어 볼륨이 있으면 앱이 그 장치로 넘겨 주므로 여기서 적용하지 않는다.
#define kVMPropertySoftwareControls 'vmsw'
#define kVMSoftwareVolume 1u
#define kVMSoftwareMute 2u
/// 장치가 보고할 출력 지연을 정한다. 값은 CFNumber(48 kHz 프레임).
/// 영상 앱은 이 값만큼 화면을 늦춰 소리와 맞추므로, 앱이 쌓아 두는 소리와 실제 출력 장치의 지연을 더해 알려 준다.
#define kVMPropertyLatency 'vmlt'
/// 앱이 정할 수 있는 가장 큰 지연(2초). 잘못된 값으로 영상이 크게 어긋나지 않게 한다.
#define kVMMaximumLatencyFrames 96000
/// 지연을 바꾸는 구성 변경의 종류. 상위 32비트로 구분한다.
#define kVMChangeLatency (1ull << 32)

#define kVMDeviceUID CFSTR("com.yun.VolumeMixer.Device")
#define kVMModelUID CFSTR("com.yun.VolumeMixer.Model")
#define kVMDeviceName CFSTR("볼륨 믹서 출력")
#define kVMManufacturer CFSTR("VolumeMixer")

#define kVMSampleRate 48000.0
#define kVMChannels 2u
#define kVMRingFrames 16384u
#define kVMMaximumClients 256u
#define kVMMinimumDecibels (-96.0f)

static os_log_t gLog;

// MARK: - 상태

typedef struct {
    _Atomic UInt32 clientID;
    pid_t pid;
    CFStringRef bundleID;
    _Atomic float targetGain;
    /// 오디오 스레드만 읽고 쓴다.
    float currentGain;
} VMClient;

static AudioServerPlugInHostRef gHost = NULL;
static _Atomic UInt32 gRefCount = 0;

static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static VMClient gClients[kVMMaximumClients];
static CFDictionaryRef gGains = NULL;
static UInt64 gReadPosition = 0;

static _Atomic UInt32 gIOCount = 0;
static _Atomic UInt64 gWriteEnd = 0;
static _Atomic UInt64 gCycleCount = 0;
static _Atomic float gMixPeak = 0;
static _Atomic float gVolumeScalar = 1;
static _Atomic UInt32 gMuted = 0;
static _Atomic UInt32 gSoftwareControls = 0;
/// 보고하는 출력 지연(프레임). 구성 변경을 수행할 때만 바꾼다.
static _Atomic UInt32 gLatencyFrames = 0;
/// 앱이 마지막으로 요청한 지연. 같은 값을 다시 받으면 구성 변경을 요청하지 않는다.
static _Atomic UInt32 gRequestedLatencyFrames = 0;
/// 오디오 스레드만 읽고 쓴다.
static float gAppliedMasterGain = 1;
static float gRing[kVMRingFrames * kVMChannels];

static Float64 gHostTicksPerFrame = 0;
static _Atomic UInt64 gAnchorHostTime = 0;
static _Atomic UInt64 gTimeStampCount = 0;

// MARK: - 형식

static AudioStreamBasicDescription VMStreamFormat(void) {
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = kVMSampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = sizeof(float) * kVMChannels;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = sizeof(float) * kVMChannels;
    format.mChannelsPerFrame = kVMChannels;
    format.mBitsPerChannel = 32;
    return format;
}

// MARK: - 접근 제한

/// 합쳐진 소리는 권한 확인 없이 읽히므로 볼륨 믹서와 시험 도구만 허용한다.
static Boolean VMClientMayAccessAudio(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    int length = proc_pidpath(pid, path, sizeof(path));
    if (length <= 0) {
        return false;
    }
    const char *name = strrchr(path, '/');
    name = name != NULL ? name + 1 : path;
    return strcmp(name, "VolumeMixer") == 0 || strcmp(name, "VMDriverTest") == 0;
}

// MARK: - 앱별 음량

/// 잠금을 잡은 상태에서 호출한다.
static float VMGainForClient(pid_t pid, CFStringRef bundleID) {
    if (gGains == NULL) {
        return 1;
    }
    float gain = 1;
    CFStringRef pidKey = CFStringCreateWithFormat(NULL, NULL, CFSTR("pid:%d"), (int)pid);
    CFNumberRef number = pidKey != NULL ? CFDictionaryGetValue(gGains, pidKey) : NULL;
    if (number == NULL && bundleID != NULL) {
        number = CFDictionaryGetValue(gGains, bundleID);
    }
    if (number != NULL && CFGetTypeID(number) == CFNumberGetTypeID()) {
        CFNumberGetValue(number, kCFNumberFloatType, &gain);
    }
    if (pidKey != NULL) {
        CFRelease(pidKey);
    }
    return gain >= 0 && gain == gain ? gain : 1;
}

static void VMApplyGains(CFDictionaryRef gains) {
    os_unfair_lock_lock(&gStateLock);
    if (gGains != NULL) {
        CFRelease(gGains);
    }
    gGains = gains != NULL ? CFRetain(gains) : NULL;
    for (UInt32 index = 0; index < kVMMaximumClients; index++) {
        VMClient *client = &gClients[index];
        if (atomic_load_explicit(&client->clientID, memory_order_relaxed) != 0) {
            atomic_store_explicit(&client->targetGain, VMGainForClient(client->pid, client->bundleID), memory_order_relaxed);
        }
    }
    os_unfair_lock_unlock(&gStateLock);
}

static VMClient *VMFindClient(UInt32 clientID) {
    for (UInt32 index = 0; index < kVMMaximumClients; index++) {
        if (atomic_load_explicit(&gClients[index].clientID, memory_order_relaxed) == clientID) {
            return &gClients[index];
        }
    }
    return NULL;
}

// MARK: - 오디오 처리(실시간)

/// 앱이 보낸 소리에 그 앱의 음량을 적용한다. 값이 튀지 않도록 버퍼 안에서 서서히 바꾼다.
static void VMProcessClientOutput(UInt32 clientID, UInt32 frames, float *samples) {
    VMClient *client = VMFindClient(clientID);
    if (client == NULL || samples == NULL || frames == 0) {
        return;
    }
    float target = atomic_load_explicit(&client->targetGain, memory_order_relaxed);
    float gain = client->currentGain;
    if (gain == 1 && target == 1) {
        return;
    }
    float step = (target - gain) / (float)frames;
    for (UInt32 frame = 0; frame < frames; frame++) {
        gain += step;
        samples[frame * 2] *= gain;
        samples[frame * 2 + 1] *= gain;
    }
    client->currentGain = target;
}

/// 합쳐진 소리를 링 버퍼에 저장한다. 하드웨어 볼륨이 없는 출력 장치라면 여기서 볼륨을 적용한다.
static void VMWriteMix(UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, const float *samples) {
    if (samples == NULL || frames == 0) {
        return;
    }
    UInt32 flags = atomic_load_explicit(&gSoftwareControls, memory_order_relaxed);
    float target = 1;
    if ((flags & kVMSoftwareVolume) != 0) {
        float scalar = atomic_load_explicit(&gVolumeScalar, memory_order_relaxed);
        target = scalar * scalar;
    }
    if ((flags & kVMSoftwareMute) != 0 && atomic_load_explicit(&gMuted, memory_order_relaxed) != 0) {
        target = 0;
    }
    float gain = gAppliedMasterGain;
    float step = (target - gain) / (float)frames;

    UInt64 start = (UInt64)cycle->mOutputTime.mSampleTime;
    UInt32 position = (UInt32)(start % kVMRingFrames);
    float peak = 0;
    for (UInt32 frame = 0; frame < frames; frame++) {
        gain += step;
        float left = samples[frame * 2] * gain;
        float right = samples[frame * 2 + 1] * gain;
        gRing[position * 2] = left;
        gRing[position * 2 + 1] = right;
        position = position + 1 == kVMRingFrames ? 0 : position + 1;
        float absLeft = left < 0 ? -left : left;
        float absRight = right < 0 ? -right : right;
        if (absLeft > peak) {
            peak = absLeft;
        }
        if (absRight > peak) {
            peak = absRight;
        }
    }
    gAppliedMasterGain = target;

    float current = atomic_load_explicit(&gMixPeak, memory_order_relaxed);
    if (peak > current) {
        atomic_store_explicit(&gMixPeak, peak, memory_order_relaxed);
    }
    atomic_store_explicit(&gWriteEnd, start + frames, memory_order_release);
    atomic_fetch_add_explicit(&gCycleCount, 1, memory_order_relaxed);
}

// MARK: - 사용자 지정 속성

/// 지난번 이후 쌓인 소리를 돌려준다. 읽는 쪽은 하나뿐이라고 가정한다.
static CFDataRef VMCopyPulledAudio(void) {
    UInt64 end = atomic_load_explicit(&gWriteEnd, memory_order_acquire);
    os_unfair_lock_lock(&gStateLock);
    UInt64 from = gReadPosition;
    // 처음 읽거나 너무 오래 쉬었으면 최근 소리부터 읽는다.
    if (from > end || end - from > kVMRingFrames / 2) {
        from = end > kVMRingFrames / 2 ? end - kVMRingFrames / 2 : 0;
    }
    gReadPosition = end;
    os_unfair_lock_unlock(&gStateLock);

    UInt32 frames = (UInt32)(end - from);
    CFIndex size = (CFIndex)(sizeof(Float64) + frames * kVMChannels * sizeof(float));
    CFMutableDataRef data = CFDataCreateMutable(NULL, size);
    if (data == NULL) {
        return NULL;
    }
    CFDataSetLength(data, size);
    UInt8 *bytes = CFDataGetMutableBytePtr(data);
    Float64 startTime = (Float64)from;
    memcpy(bytes, &startTime, sizeof(startTime));
    float *destination = (float *)(void *)(bytes + sizeof(Float64));
    UInt32 offset = (UInt32)(from % kVMRingFrames);
    UInt32 first = frames < kVMRingFrames - offset ? frames : kVMRingFrames - offset;
    memcpy(destination, &gRing[offset * kVMChannels], first * kVMChannels * sizeof(float));
    if (first < frames) {
        memcpy(destination + first * kVMChannels, gRing, (frames - first) * kVMChannels * sizeof(float));
    }
    return data;
}

static CFStringRef VMCopyStatus(void) {
    CFMutableStringRef status = CFStringCreateMutable(NULL, 0);
    float peak = atomic_exchange_explicit(&gMixPeak, 0, memory_order_relaxed);
    CFStringAppendFormat(status, NULL, CFSTR("io=%u cycles=%llu writeEnd=%llu mixPeak=%.5f"),
                         (unsigned)atomic_load(&gIOCount),
                         (unsigned long long)atomic_load(&gCycleCount),
                         (unsigned long long)atomic_load(&gWriteEnd),
                         (double)peak);
    os_unfair_lock_lock(&gStateLock);
    for (UInt32 index = 0; index < kVMMaximumClients; index++) {
        VMClient *client = &gClients[index];
        if (atomic_load_explicit(&client->clientID, memory_order_relaxed) != 0) {
            CFStringAppendFormat(status, NULL, CFSTR("\nclient id=%u pid=%d bundle=%@ gain=%.3f"),
                                 (unsigned)client->clientID, (int)client->pid,
                                 client->bundleID != NULL ? client->bundleID : CFSTR("-"),
                                 (double)atomic_load(&client->targetGain));
        }
    }
    os_unfair_lock_unlock(&gStateLock);
    return status;
}

// MARK: - 속성 공통

#define VM_RETURN_VALUE(type, value)                                                                                   \
    do {                                                                                                               \
        if (inDataSize < sizeof(type)) {                                                                               \
            return kAudioHardwareBadPropertySizeError;                                                                 \
        }                                                                                                              \
        *((type *)outData) = (value);                                                                                  \
        *outDataSize = sizeof(type);                                                                                   \
        return noErr;                                                                                                  \
    } while (0)

static UInt32 VMObjectIDCount(UInt32 size) {
    return size / sizeof(AudioObjectID);
}

// MARK: - 플러그인 속성

static Boolean VMPlugInHasProperty(const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyBoxList:
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyDeviceList:
    case kAudioPlugInPropertyTranslateUIDToDevice:
    case kAudioPlugInPropertyResourceBundle:
        return true;
    default:
        return false;
    }
}

static OSStatus VMPlugInGetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
        *outDataSize = sizeof(AudioClassID);
        return noErr;
    case kAudioObjectPropertyOwner:
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyTranslateUIDToDevice:
        *outDataSize = sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyManufacturer:
    case kAudioPlugInPropertyResourceBundle:
        *outDataSize = sizeof(CFStringRef);
        return noErr;
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList:
        *outDataSize = sizeof(AudioObjectID);
        return noErr;
    case kAudioPlugInPropertyBoxList:
        *outDataSize = 0;
        return noErr;
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VMPlugInGetPropertyData(const AudioObjectPropertyAddress *address, UInt32 inQualifierDataSize,
                                        const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        VM_RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        VM_RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner:
        VM_RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer:
        VM_RETURN_VALUE(CFStringRef, kVMManufacturer);
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList:
        if (VMObjectIDCount(inDataSize) >= 1) {
            ((AudioObjectID *)outData)[0] = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
        } else {
            *outDataSize = 0;
        }
        return noErr;
    case kAudioPlugInPropertyBoxList:
        *outDataSize = 0;
        return noErr;
    case kAudioPlugInPropertyTranslateUIDToBox:
        VM_RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        if (inDataSize < sizeof(AudioObjectID) || inQualifierDataSize != sizeof(CFStringRef) || inQualifierData == NULL) {
            return kAudioHardwareBadPropertySizeError;
        }
        CFStringRef uid = *(const CFStringRef *)inQualifierData;
        *(AudioObjectID *)outData = uid != NULL && CFEqual(uid, kVMDeviceUID) ? kObjectID_Device : kAudioObjectUnknown;
        *outDataSize = sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioPlugInPropertyResourceBundle:
        VM_RETURN_VALUE(CFStringRef, CFSTR(""));
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - 볼륨과 음소거 컨트롤

/// macOS 볼륨 키와 제어 센터의 소리 막대가 이 컨트롤을 조작한다.
static Float32 VMScalarToDecibels(Float32 scalar) {
    if (scalar <= 0) {
        return kVMMinimumDecibels;
    }
    Float32 decibels = 20.0f * log10f(scalar * scalar);
    return decibels < kVMMinimumDecibels ? kVMMinimumDecibels : decibels;
}

static Float32 VMDecibelsToScalar(Float32 decibels) {
    if (decibels <= kVMMinimumDecibels) {
        return 0;
    }
    return sqrtf(powf(10.0f, decibels / 20.0f));
}

static Float32 VMClampScalar(Float32 scalar) {
    if (scalar != scalar || scalar < 0) {
        return 0;
    }
    return scalar > 1 ? 1 : scalar;
}

static void VMNotifyVolumeChanged(void) {
    if (gHost == NULL) {
        return;
    }
    AudioObjectPropertyAddress addresses[2] = {
        {kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
        {kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
    };
    gHost->PropertiesChanged(gHost, kObjectID_VolumeOutput, 2, addresses);
}

static void VMNotifyMuteChanged(void) {
    if (gHost == NULL) {
        return;
    }
    AudioObjectPropertyAddress address = {kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    gHost->PropertiesChanged(gHost, kObjectID_MuteOutput, 1, &address);
}

static Boolean VMControlHasProperty(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioControlPropertyScope:
    case kAudioControlPropertyElement:
        return true;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyDecibelRange:
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        return object == kObjectID_VolumeOutput;
    case kAudioBooleanControlPropertyValue:
        return object == kObjectID_MuteOutput;
    default:
        return false;
    }
}

static OSStatus VMControlGetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
        *outDataSize = sizeof(AudioClassID);
        return noErr;
    case kAudioObjectPropertyOwner:
        *outDataSize = sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = 0;
        return noErr;
    case kAudioControlPropertyScope:
        *outDataSize = sizeof(AudioObjectPropertyScope);
        return noErr;
    case kAudioControlPropertyElement:
        *outDataSize = sizeof(AudioObjectPropertyElement);
        return noErr;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        *outDataSize = sizeof(Float32);
        return noErr;
    case kAudioLevelControlPropertyDecibelRange:
        *outDataSize = sizeof(AudioValueRange);
        return noErr;
    case kAudioBooleanControlPropertyValue:
        *outDataSize = sizeof(UInt32);
        return noErr;
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VMControlGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        VM_RETURN_VALUE(AudioClassID, object == kObjectID_VolumeOutput ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
    case kAudioObjectPropertyClass:
        VM_RETURN_VALUE(AudioClassID, object == kObjectID_VolumeOutput ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
    case kAudioObjectPropertyOwner:
        VM_RETURN_VALUE(AudioObjectID, kObjectID_Device);
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = 0;
        return noErr;
    case kAudioControlPropertyScope:
        VM_RETURN_VALUE(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement:
        VM_RETURN_VALUE(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
    case kAudioLevelControlPropertyScalarValue:
        VM_RETURN_VALUE(Float32, atomic_load(&gVolumeScalar));
    case kAudioLevelControlPropertyDecibelValue:
        VM_RETURN_VALUE(Float32, VMScalarToDecibels(atomic_load(&gVolumeScalar)));
    case kAudioLevelControlPropertyDecibelRange: {
        AudioValueRange range = {kVMMinimumDecibels, 0};
        VM_RETURN_VALUE(AudioValueRange, range);
    }
    case kAudioLevelControlPropertyConvertScalarToDecibels:
        if (inDataSize < sizeof(Float32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        *(Float32 *)outData = VMScalarToDecibels(VMClampScalar(*(Float32 *)outData));
        *outDataSize = sizeof(Float32);
        return noErr;
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        if (inDataSize < sizeof(Float32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        *(Float32 *)outData = VMDecibelsToScalar(*(Float32 *)outData);
        *outDataSize = sizeof(Float32);
        return noErr;
    case kAudioBooleanControlPropertyValue:
        VM_RETURN_VALUE(UInt32, atomic_load(&gMuted));
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VMControlSetPropertyData(const AudioObjectPropertyAddress *address, UInt32 inDataSize, const void *inData) {
    switch (address->mSelector) {
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue: {
        if (inDataSize < sizeof(Float32) || inData == NULL) {
            return kAudioHardwareBadPropertySizeError;
        }
        Float32 value = *(const Float32 *)inData;
        Float32 scalar = address->mSelector == kAudioLevelControlPropertyScalarValue ? VMClampScalar(value) : VMClampScalar(VMDecibelsToScalar(value));
        Float32 previous = atomic_exchange(&gVolumeScalar, scalar);
        if (previous != scalar) {
            VMNotifyVolumeChanged();
        }
        return noErr;
    }
    case kAudioBooleanControlPropertyValue: {
        if (inDataSize < sizeof(UInt32) || inData == NULL) {
            return kAudioHardwareBadPropertySizeError;
        }
        UInt32 muted = *(const UInt32 *)inData != 0 ? 1 : 0;
        UInt32 previous = atomic_exchange(&gMuted, muted);
        if (previous != muted) {
            VMNotifyMuteChanged();
        }
        return noErr;
    }
    default:
        return kAudioHardwareUnsupportedOperationError;
    }
}

// MARK: - 지연

static Boolean VMIsLatencyChange(UInt64 action) {
    return (action & ~(UInt64)UINT32_MAX) == kVMChangeLatency;
}

/// 요청한 지연을 반영하지 못했으면 같은 값을 다시 요청할 수 있게 한다. 그 사이 새 값을 요청했으면 그대로 둔다.
static void VMForgetLatencyRequest(UInt32 frames) {
    UInt32 expected = frames;
    atomic_compare_exchange_strong(&gRequestedLatencyFrames, &expected, atomic_load(&gLatencyFrames));
}

static void VMRequestLatencyChange(void *context) {
    UInt64 action = (UInt64)(uintptr_t)context;
    AudioServerPlugInHostRef host = gHost;
    OSStatus status = host != NULL ? host->RequestDeviceConfigurationChange(host, kObjectID_Device, action, NULL) : kAudioHardwareNotRunningError;
    if (status != noErr) {
        os_log_error(gLog, "latency change request failed status=%d", (int)status);
        VMForgetLatencyRequest((UInt32)action);
    }
}

/// 지연은 클라이언트가 소리의 재생 시각을 계산하는 데 쓰므로 입출력 중에 바로 바꾸지 않는다.
/// 호스트에 구성 변경을 요청하면, 호스트가 입출력을 멈춘 뒤 VMPerformConfigurationChange를 불러 바꾼다.
static void VMRequestLatency(UInt32 frames) {
    if (atomic_exchange(&gRequestedLatencyFrames, frames) == frames) {
        return;
    }
    // 속성을 설정하는 호출 안에서 호스트를 다시 부르지 않도록 다른 스레드에서 요청한다.
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), (void *)(uintptr_t)(kVMChangeLatency | frames), VMRequestLatencyChange);
}

// MARK: - 장치 속성

static Boolean VMDeviceHasProperty(const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioObjectPropertyControlList:
    case kAudioObjectPropertyCustomPropertyInfoList:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyRelatedDevices:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertyStreams:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyNominalSampleRate:
    case kAudioDevicePropertyAvailableNominalSampleRates:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyPreferredChannelsForStereo:
    case kAudioDevicePropertyPreferredChannelLayout:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kVMPropertyPull:
    case kVMPropertyGains:
    case kVMPropertyStatus:
    case kVMPropertySoftwareControls:
    case kVMPropertyLatency:
        return true;
    default:
        return false;
    }
}

static UInt32 VMChannelLayoutSize(void) {
    return (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kVMChannels * sizeof(AudioChannelDescription));
}

static OSStatus VMDeviceGetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
        *outDataSize = sizeof(AudioClassID);
        return noErr;
    case kAudioObjectPropertyOwner:
    case kAudioDevicePropertyRelatedDevices:
        *outDataSize = sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
        *outDataSize = sizeof(CFStringRef);
        return noErr;
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = address->mScope == kAudioObjectPropertyScopeInput ? 0 : 3 * sizeof(AudioObjectID);
        return noErr;
    case kAudioDevicePropertyStreams:
        *outDataSize = address->mScope == kAudioObjectPropertyScopeInput ? 0 : sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyControlList:
        *outDataSize = 2 * sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyCustomPropertyInfoList:
        *outDataSize = 5 * sizeof(AudioServerPlugInCustomPropertyInfo);
        return noErr;
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyZeroTimeStampPeriod:
        *outDataSize = sizeof(UInt32);
        return noErr;
    case kAudioDevicePropertyNominalSampleRate:
        *outDataSize = sizeof(Float64);
        return noErr;
    case kAudioDevicePropertyAvailableNominalSampleRates:
        *outDataSize = sizeof(AudioValueRange);
        return noErr;
    case kAudioDevicePropertyPreferredChannelsForStereo:
        *outDataSize = 2 * sizeof(UInt32);
        return noErr;
    case kAudioDevicePropertyPreferredChannelLayout:
        *outDataSize = VMChannelLayoutSize();
        return noErr;
    case kVMPropertyPull:
    case kVMPropertyGains:
    case kVMPropertySoftwareControls:
    case kVMPropertyLatency:
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    case kVMPropertyStatus:
        *outDataSize = sizeof(CFStringRef);
        return noErr;
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VMDeviceGetPropertyData(pid_t clientPID, const AudioObjectPropertyAddress *address, UInt32 inDataSize,
                                        UInt32 *outDataSize, void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        VM_RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        VM_RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner:
        VM_RETURN_VALUE(AudioObjectID, kObjectID_PlugIn);
    case kAudioObjectPropertyName:
        VM_RETURN_VALUE(CFStringRef, kVMDeviceName);
    case kAudioObjectPropertyManufacturer:
        VM_RETURN_VALUE(CFStringRef, kVMManufacturer);
    case kAudioDevicePropertyDeviceUID:
        VM_RETURN_VALUE(CFStringRef, kVMDeviceUID);
    case kAudioDevicePropertyModelUID:
        VM_RETURN_VALUE(CFStringRef, kVMModelUID);
    case kAudioObjectPropertyOwnedObjects: {
        static const AudioObjectID owned[3] = {kObjectID_StreamOutput, kObjectID_VolumeOutput, kObjectID_MuteOutput};
        UInt32 count = address->mScope == kAudioObjectPropertyScopeInput ? 0 : VMObjectIDCount(inDataSize);
        if (count > 3) {
            count = 3;
        }
        memcpy(outData, owned, count * sizeof(AudioObjectID));
        *outDataSize = count * sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioDevicePropertyStreams:
        if (address->mScope != kAudioObjectPropertyScopeInput && VMObjectIDCount(inDataSize) >= 1) {
            ((AudioObjectID *)outData)[0] = kObjectID_StreamOutput;
            *outDataSize = sizeof(AudioObjectID);
        } else {
            *outDataSize = 0;
        }
        return noErr;
    case kAudioObjectPropertyControlList: {
        static const AudioObjectID controls[2] = {kObjectID_VolumeOutput, kObjectID_MuteOutput};
        UInt32 count = VMObjectIDCount(inDataSize);
        if (count > 2) {
            count = 2;
        }
        memcpy(outData, controls, count * sizeof(AudioObjectID));
        *outDataSize = count * sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioObjectPropertyCustomPropertyInfoList: {
        UInt32 count = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
        AudioServerPlugInCustomPropertyInfo infos[5] = {
            {kVMPropertyPull, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
            {kVMPropertyGains, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
            {kVMPropertyStatus, kAudioServerPlugInCustomPropertyDataTypeCFString, kAudioServerPlugInCustomPropertyDataTypeNone},
            {kVMPropertySoftwareControls, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
            {kVMPropertyLatency, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
        };
        if (count > 5) {
            count = 5;
        }
        memcpy(outData, infos, count * sizeof(AudioServerPlugInCustomPropertyInfo));
        *outDataSize = count * sizeof(AudioServerPlugInCustomPropertyInfo);
        return noErr;
    }
    case kAudioDevicePropertyTransportType:
        VM_RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyRelatedDevices:
        VM_RETURN_VALUE(AudioObjectID, kObjectID_Device);
    case kAudioDevicePropertyClockDomain:
        VM_RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyDeviceIsAlive:
        VM_RETURN_VALUE(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning:
        VM_RETURN_VALUE(UInt32, atomic_load(&gIOCount) > 0 ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        VM_RETURN_VALUE(UInt32, address->mScope == kAudioObjectPropertyScopeInput ? 0 : 1);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        VM_RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyLatency:
        VM_RETURN_VALUE(UInt32, atomic_load(&gLatencyFrames));
    case kAudioDevicePropertySafetyOffset:
        VM_RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyIsHidden:
        VM_RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyZeroTimeStampPeriod:
        VM_RETURN_VALUE(UInt32, kVMRingFrames);
    case kAudioDevicePropertyNominalSampleRate:
        VM_RETURN_VALUE(Float64, kVMSampleRate);
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange range = {kVMSampleRate, kVMSampleRate};
        VM_RETURN_VALUE(AudioValueRange, range);
    }
    case kAudioDevicePropertyPreferredChannelsForStereo:
        if (inDataSize < 2 * sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        ((UInt32 *)outData)[0] = 1;
        ((UInt32 *)outData)[1] = 2;
        *outDataSize = 2 * sizeof(UInt32);
        return noErr;
    case kAudioDevicePropertyPreferredChannelLayout: {
        UInt32 size = VMChannelLayoutSize();
        if (inDataSize < size) {
            return kAudioHardwareBadPropertySizeError;
        }
        AudioChannelLayout *layout = (AudioChannelLayout *)outData;
        memset(layout, 0, size);
        layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        layout->mNumberChannelDescriptions = kVMChannels;
        for (UInt32 index = 0; index < kVMChannels; index++) {
            layout->mChannelDescriptions[index].mChannelLabel = kAudioChannelLabel_Left + index;
        }
        *outDataSize = size;
        return noErr;
    }
    case kVMPropertyPull: {
        if (inDataSize < sizeof(CFPropertyListRef)) {
            return kAudioHardwareBadPropertySizeError;
        }
        if (!VMClientMayAccessAudio(clientPID)) {
            os_log_error(gLog, "denied audio access for pid %d", (int)clientPID);
            return kAudioHardwareIllegalOperationError;
        }
        *(CFPropertyListRef *)outData = VMCopyPulledAudio();
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    }
    case kVMPropertyGains: {
        if (inDataSize < sizeof(CFPropertyListRef)) {
            return kAudioHardwareBadPropertySizeError;
        }
        os_unfair_lock_lock(&gStateLock);
        CFDictionaryRef gains = gGains != NULL ? CFRetain(gGains) : CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        os_unfair_lock_unlock(&gStateLock);
        *(CFPropertyListRef *)outData = gains;
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    }
    case kVMPropertyStatus:
        VM_RETURN_VALUE(CFStringRef, VMCopyStatus());
    case kVMPropertySoftwareControls: {
        if (inDataSize < sizeof(CFPropertyListRef)) {
            return kAudioHardwareBadPropertySizeError;
        }
        int flags = (int)atomic_load(&gSoftwareControls);
        *(CFPropertyListRef *)outData = CFNumberCreate(NULL, kCFNumberIntType, &flags);
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    }
    case kVMPropertyLatency: {
        if (inDataSize < sizeof(CFPropertyListRef)) {
            return kAudioHardwareBadPropertySizeError;
        }
        int frames = (int)atomic_load(&gLatencyFrames);
        *(CFPropertyListRef *)outData = CFNumberCreate(NULL, kCFNumberIntType, &frames);
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    }
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - 스트림 속성

static Boolean VMStreamHasProperty(const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency:
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        return true;
    default:
        return false;
    }
}

static OSStatus VMStreamGetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
        *outDataSize = sizeof(AudioClassID);
        return noErr;
    case kAudioObjectPropertyOwner:
        *outDataSize = sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = 0;
        return noErr;
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency:
        *outDataSize = sizeof(UInt32);
        return noErr;
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
        *outDataSize = sizeof(AudioStreamBasicDescription);
        return noErr;
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        *outDataSize = sizeof(AudioStreamRangedDescription);
        return noErr;
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VMStreamGetPropertyData(const AudioObjectPropertyAddress *address, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        VM_RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        VM_RETURN_VALUE(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner:
        VM_RETURN_VALUE(AudioObjectID, kObjectID_Device);
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = 0;
        return noErr;
    case kAudioStreamPropertyIsActive:
        VM_RETURN_VALUE(UInt32, 1);
    case kAudioStreamPropertyDirection:
        VM_RETURN_VALUE(UInt32, 0);
    case kAudioStreamPropertyTerminalType:
        VM_RETURN_VALUE(UInt32, kAudioStreamTerminalTypeSpeaker);
    case kAudioStreamPropertyStartingChannel:
        VM_RETURN_VALUE(UInt32, 1);
    case kAudioStreamPropertyLatency:
        VM_RETURN_VALUE(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
        VM_RETURN_VALUE(AudioStreamBasicDescription, VMStreamFormat());
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription ranged;
        memset(&ranged, 0, sizeof(ranged));
        ranged.mFormat = VMStreamFormat();
        ranged.mSampleRateRange.mMinimum = kVMSampleRate;
        ranged.mSampleRateRange.mMaximum = kVMSampleRate;
        VM_RETURN_VALUE(AudioStreamRangedDescription, ranged);
    }
    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - COM 인터페이스

static HRESULT VMQueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG VMAddRef(void *inDriver);
static ULONG VMRelease(void *inDriver);
static OSStatus VMInitialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus VMCreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus VMDestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus VMAddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus VMRemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus VMPerformConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus VMAbortConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static Boolean VMHasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus VMIsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus VMGetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus VMGetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus VMSetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus VMStartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus VMStopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus VMGetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus VMWillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus VMBeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus VMDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus VMEndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    VMQueryInterface,
    VMAddRef,
    VMRelease,
    VMInitialize,
    VMCreateDevice,
    VMDestroyDevice,
    VMAddDeviceClient,
    VMRemoveDeviceClient,
    VMPerformConfigurationChange,
    VMAbortConfigurationChange,
    VMHasProperty,
    VMIsPropertySettable,
    VMGetPropertyDataSize,
    VMGetPropertyData,
    VMSetPropertyData,
    VMStartIO,
    VMStopIO,
    VMGetZeroTimeStamp,
    VMWillDoIOOperation,
    VMBeginIOOperation,
    VMDoIOOperation,
    VMEndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePointer = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePointer;

/// Info.plist의 CFPlugInFactories에서 이 이름으로 찾는다.
void *VMDriverCreate(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID);
void *VMDriverCreate(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    return CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID) ? gDriverRef : NULL;
}

static HRESULT VMQueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) {
        return kAudioHardwareBadObjectError;
    }
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG VMAddRef(void *inDriver) {
    if (inDriver != gDriverRef) {
        return 0;
    }
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG VMRelease(void *inDriver) {
    if (inDriver != gDriverRef) {
        return 0;
    }
    UInt32 count = atomic_load(&gRefCount);
    if (count == 0) {
        return 0;
    }
    return atomic_fetch_sub(&gRefCount, 1) - 1;
}

// MARK: - 기본 동작

static OSStatus VMInitialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    gHost = inHost;
    gLog = os_log_create("com.yun.VolumeMixer.Driver", "driver");
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    Float64 hostClockFrequency = 1000000000.0 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = hostClockFrequency / kVMSampleRate;
    os_log(gLog, "driver initialized");
    return noErr;
}

static OSStatus VMCreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver;
    (void)inDescription;
    (void)inClientInfo;
    (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus VMDestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver;
    (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus VMAddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device || inClientInfo == NULL) {
        return kAudioHardwareBadObjectError;
    }
    OSStatus status = kAudioHardwareIllegalOperationError;
    os_unfair_lock_lock(&gStateLock);
    for (UInt32 index = 0; index < kVMMaximumClients; index++) {
        VMClient *client = &gClients[index];
        if (atomic_load_explicit(&client->clientID, memory_order_relaxed) == 0) {
            client->pid = inClientInfo->mProcessID;
            client->bundleID = inClientInfo->mBundleID != NULL ? CFStringCreateCopy(NULL, inClientInfo->mBundleID) : NULL;
            float gain = VMGainForClient(client->pid, client->bundleID);
            client->currentGain = gain;
            atomic_store_explicit(&client->targetGain, gain, memory_order_relaxed);
            atomic_store_explicit(&client->clientID, inClientInfo->mClientID, memory_order_release);
            status = noErr;
            break;
        }
    }
    os_unfair_lock_unlock(&gStateLock);
    return status;
}

static OSStatus VMRemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device || inClientInfo == NULL) {
        return kAudioHardwareBadObjectError;
    }
    os_unfair_lock_lock(&gStateLock);
    VMClient *client = VMFindClient(inClientInfo->mClientID);
    if (client != NULL) {
        atomic_store_explicit(&client->clientID, 0, memory_order_release);
        if (client->bundleID != NULL) {
            CFRelease(client->bundleID);
            client->bundleID = NULL;
        }
    }
    os_unfair_lock_unlock(&gStateLock);
    return noErr;
}

static OSStatus VMPerformConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver;
    (void)inChangeInfo;
    if (inDeviceObjectID == kObjectID_Device && VMIsLatencyChange(inChangeAction)) {
        // 요청이 여럿 쌓였거나 순서가 바뀌어도 마지막에 요청한 값이 남게 한다.
        UInt32 frames = atomic_load(&gRequestedLatencyFrames);
        if (atomic_exchange(&gLatencyFrames, frames) != frames) {
            os_log(gLog, "latency=%u", (unsigned)frames);
        }
    }
    return noErr;
}

static OSStatus VMAbortConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver;
    (void)inChangeInfo;
    if (inDeviceObjectID == kObjectID_Device && VMIsLatencyChange(inChangeAction)) {
        VMForgetLatencyRequest((UInt32)inChangeAction);
    }
    return noErr;
}

// MARK: - 속성 진입점

static Boolean VMHasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) {
        return false;
    }
    switch (inObjectID) {
    case kObjectID_PlugIn:
        return VMPlugInHasProperty(inAddress);
    case kObjectID_Device:
        return VMDeviceHasProperty(inAddress);
    case kObjectID_StreamOutput:
        return VMStreamHasProperty(inAddress);
    case kObjectID_VolumeOutput:
    case kObjectID_MuteOutput:
        return VMControlHasProperty(inObjectID, inAddress);
    default:
        return false;
    }
}

static OSStatus VMIsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    if (!VMHasProperty(inDriver, inObjectID, inClientProcessID, inAddress) || outIsSettable == NULL) {
        return kAudioHardwareUnknownPropertyError;
    }
    switch (inObjectID) {
    case kObjectID_Device:
        *outIsSettable = inAddress->mSelector == kVMPropertyGains || inAddress->mSelector == kVMPropertySoftwareControls
            || inAddress->mSelector == kVMPropertyLatency;
        break;
    case kObjectID_VolumeOutput:
        *outIsSettable = inAddress->mSelector == kAudioLevelControlPropertyScalarValue || inAddress->mSelector == kAudioLevelControlPropertyDecibelValue;
        break;
    case kObjectID_MuteOutput:
        *outIsSettable = inAddress->mSelector == kAudioBooleanControlPropertyValue;
        break;
    default:
        *outIsSettable = false;
        break;
    }
    return noErr;
}

static OSStatus VMGetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inClientProcessID;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
    case kObjectID_PlugIn:
        return VMPlugInGetPropertyDataSize(inAddress, outDataSize);
    case kObjectID_Device:
        return VMDeviceGetPropertyDataSize(inAddress, outDataSize);
    case kObjectID_StreamOutput:
        return VMStreamGetPropertyDataSize(inAddress, outDataSize);
    case kObjectID_VolumeOutput:
    case kObjectID_MuteOutput:
        return VMControlGetPropertyDataSize(inAddress, outDataSize);
    default:
        return kAudioHardwareBadObjectError;
    }
}

static OSStatus VMGetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL || outData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
    case kObjectID_PlugIn:
        return VMPlugInGetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
    case kObjectID_Device:
        return VMDeviceGetPropertyData(inClientProcessID, inAddress, inDataSize, outDataSize, outData);
    case kObjectID_StreamOutput:
        return VMStreamGetPropertyData(inAddress, inDataSize, outDataSize, outData);
    case kObjectID_VolumeOutput:
    case kObjectID_MuteOutput:
        return VMControlGetPropertyData(inObjectID, inAddress, inDataSize, outDataSize, outData);
    default:
        return kAudioHardwareBadObjectError;
    }
}

static OSStatus VMSetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (inObjectID == kObjectID_VolumeOutput || inObjectID == kObjectID_MuteOutput) {
        return VMControlSetPropertyData(inAddress, inDataSize, inData);
    }
    if (inObjectID != kObjectID_Device) {
        return kAudioHardwareUnsupportedOperationError;
    }
    if (inAddress->mSelector != kVMPropertyGains && inAddress->mSelector != kVMPropertySoftwareControls
        && inAddress->mSelector != kVMPropertyLatency) {
        return kAudioHardwareUnsupportedOperationError;
    }
    // 음량이나 지연을 바꾸면 다른 앱의 소리에 영향을 주므로 소리를 읽을 수 있는 프로세스만 허용한다.
    if (!VMClientMayAccessAudio(inClientProcessID)) {
        return kAudioHardwareIllegalOperationError;
    }
    if (inDataSize < sizeof(CFPropertyListRef) || inData == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    CFPropertyListRef value = *(const CFPropertyListRef *)inData;
    if (value == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (inAddress->mSelector == kVMPropertySoftwareControls) {
        int flags = 0;
        if (CFGetTypeID(value) != CFNumberGetTypeID() || !CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &flags)) {
            return kAudioHardwareIllegalOperationError;
        }
        atomic_store(&gSoftwareControls, (UInt32)flags);
        return noErr;
    }
    if (inAddress->mSelector == kVMPropertyLatency) {
        SInt64 frames = -1;
        if (CFGetTypeID(value) != CFNumberGetTypeID() || !CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &frames)
            || frames < 0 || frames > kVMMaximumLatencyFrames) {
            return kAudioHardwareIllegalOperationError;
        }
        VMRequestLatency((UInt32)frames);
        return noErr;
    }
    if (CFGetTypeID(value) != CFDictionaryGetTypeID()) {
        return kAudioHardwareIllegalOperationError;
    }
    VMApplyGains((CFDictionaryRef)value);
    return noErr;
}

// MARK: - 입출력

static OSStatus VMStartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (atomic_fetch_add(&gIOCount, 1) == 0) {
        atomic_store(&gTimeStampCount, 0);
        atomic_store(&gAnchorHostTime, mach_absolute_time());
        atomic_store(&gWriteEnd, 0);
        os_unfair_lock_lock(&gStateLock);
        gReadPosition = 0;
        os_unfair_lock_unlock(&gStateLock);
    }
    return noErr;
}

static OSStatus VMStopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    UInt32 count = atomic_load(&gIOCount);
    if (count > 0) {
        atomic_fetch_sub(&gIOCount, 1);
    }
    return noErr;
}

static OSStatus VMGetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kVMRingFrames;
    UInt64 anchor = atomic_load_explicit(&gAnchorHostTime, memory_order_relaxed);
    UInt64 count = atomic_load_explicit(&gTimeStampCount, memory_order_relaxed);
    UInt64 next = anchor + (UInt64)((Float64)(count + 1) * ticksPerRing);
    if (next <= now) {
        count++;
        atomic_store_explicit(&gTimeStampCount, count, memory_order_relaxed);
    }
    *outSampleTime = (Float64)count * (Float64)kVMRingFrames;
    *outHostTime = anchor + (UInt64)((Float64)count * ticksPerRing);
    *outSeed = 1;
    return noErr;
}

static OSStatus VMWillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    Boolean willDo = inOperationID == kAudioServerPlugInIOOperationProcessOutput || inOperationID == kAudioServerPlugInIOOperationWriteMix;
    if (outWillDo != NULL) {
        *outWillDo = willDo;
    }
    if (outWillDoInPlace != NULL) {
        *outWillDoInPlace = true;
    }
    return noErr;
}

static OSStatus VMBeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return inDriver == gDriverRef && inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus VMDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inStreamObjectID;
    (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    switch (inOperationID) {
    case kAudioServerPlugInIOOperationProcessOutput:
        VMProcessClientOutput(inClientID, inIOBufferFrameSize, (float *)ioMainBuffer);
        break;
    case kAudioServerPlugInIOOperationWriteMix:
        VMWriteMix(inIOBufferFrameSize, inIOCycleInfo, (const float *)ioMainBuffer);
        break;
    default:
        break;
    }
    return noErr;
}

static OSStatus VMEndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return inDriver == gDriverRef && inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}
