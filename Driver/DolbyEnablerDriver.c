//
//  DolbyEnablerDriver.c
//  CoreAudio AudioServerPlugIn virtual 12-channel (7.1.4 Dolby Atmos) loopback driver.
//

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

#pragma mark - Constants & Object IDs

// Factory UUID: 7E6A3E10-9D2B-4F8C-A1B2-C3D4E5F60714
#define kPlugIn_BundleID        "com.dolbyenabler.audio.driver"
#define kDevice_UID             "DolbyEnabler_714_Spatial_UID"
#define kDevice_ModelUID        "DolbyEnabler_714_Model_UID"
#define kDevice_Name            "DolbyEnabler 7.1.4 Spatial"
#define kDevice_Manufacturer    "DolbyEnabler"

#define kNumChannels            12
#define kDefaultSampleRate      48000.0
#define kRingBufferFrames       16384   // ~341ms at 48kHz (power of 2)
#define kZeroTimeStampPeriod    512

enum {
    kObjectID_PlugIn            = kAudioObjectPlugInObject, // 1
    kObjectID_Device            = 2,
    kObjectID_Stream_Input      = 3,
    kObjectID_Stream_Output     = 4,
    kObjectID_Volume_Output     = 5,
    kObjectID_Mute_Output       = 6
};

#pragma mark - State

static pthread_mutex_t          gPlugIn_StateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32                   gPlugIn_RefCount = 0;
static AudioServerPlugInHostRef gPlugIn_Host = NULL;

static Float64                  gDevice_SampleRate = kDefaultSampleRate;
static _Atomic UInt32           gDevice_IOIsRunning = 0;
static UInt64                   gDevice_NumberTimeStamps = 0;
static Float64                  gDevice_HostTicksPerFrame = 0.0;
static UInt64                   gDevice_AnchorHostTime = 0;

static Float32                  gVolume_Output = 1.0f;
static UInt32                   gMute_Output = 0;

// Lock-free-friendly ring buffer protected by atomic write/read frame counters
static Float32                  gRingBuffer[kRingBufferFrames * kNumChannels];
static _Atomic UInt64           gRingWriteFrame = 0;
static _Atomic UInt64           gRingReadFrame = 0;

static void UpdateHostTicksPerFrame(void) {
    struct mach_timebase_info timebase;
    mach_timebase_info(&timebase);
    Float64 hostClockFreq = ((Float64)timebase.denom / (Float64)timebase.numer) * 1000000000.0;
    gDevice_HostTicksPerFrame = hostClockFreq / gDevice_SampleRate;
}

#pragma mark - Channel Layout (7.1.4 Atmos)

static void Fill714ChannelLayout(AudioChannelLayout* outLayout) {
    memset(outLayout, 0, sizeof(AudioChannelLayout));
    outLayout->mChannelLayoutTag = kAudioChannelLayoutTag_Atmos_7_1_4;
    outLayout->mChannelBitmap = 0;
    outLayout->mNumberChannelDescriptions = 0;
}

#pragma mark - Forward Declarations

static HRESULT  PlugIn_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    PlugIn_AddRef(void* inDriver);
static ULONG    PlugIn_Release(void* inDriver);
static OSStatus PlugIn_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus PlugIn_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus PlugIn_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus PlugIn_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus PlugIn_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus PlugIn_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus PlugIn_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);

static Boolean  PlugIn_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus PlugIn_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus PlugIn_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus PlugIn_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus PlugIn_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);

static OSStatus PlugIn_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus PlugIn_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus PlugIn_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus PlugIn_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus PlugIn_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus PlugIn_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus PlugIn_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gPlugIn_Interface = {
    NULL,
    PlugIn_QueryInterface,
    PlugIn_AddRef,
    PlugIn_Release,
    PlugIn_Initialize,
    PlugIn_CreateDevice,
    PlugIn_DestroyDevice,
    PlugIn_AddDeviceClient,
    PlugIn_RemoveDeviceClient,
    PlugIn_PerformDeviceConfigurationChange,
    PlugIn_AbortDeviceConfigurationChange,
    PlugIn_HasProperty,
    PlugIn_IsPropertySettable,
    PlugIn_GetPropertyDataSize,
    PlugIn_GetPropertyData,
    PlugIn_SetPropertyData,
    PlugIn_StartIO,
    PlugIn_StopIO,
    PlugIn_GetZeroTimeStamp,
    PlugIn_WillDoIOOperation,
    PlugIn_BeginIOOperation,
    PlugIn_DoIOOperation,
    PlugIn_EndIOOperation
};

static AudioServerPlugInDriverInterface* gPlugIn_InterfacePtr = &gPlugIn_Interface;
static AudioServerPlugInDriverRef        gPlugIn_DriverRef = &gPlugIn_InterfacePtr;

#pragma mark - Factory

void* DolbyEnablerDriverFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        PlugIn_AddRef(gPlugIn_DriverRef);
        return gPlugIn_DriverRef;
    }
    return NULL;
}

#pragma mark - IUnknown & Lifecycle

static HRESULT PlugIn_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    (void)inDriver;
    if (outInterface == NULL) return E_POINTER;
    CFUUIDRef requestedUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requestedUUID == NULL) return E_NOINTERFACE;

    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requestedUUID, IUnknownUUID) || CFEqual(requestedUUID, kAudioServerPlugInDriverInterfaceUUID)) {
        PlugIn_AddRef(gPlugIn_DriverRef);
        *outInterface = gPlugIn_DriverRef;
        result = S_OK;
    }
    CFRelease(requestedUUID);
    return result;
}

static ULONG PlugIn_AddRef(void* inDriver) {
    (void)inDriver;
    pthread_mutex_lock(&gPlugIn_StateMutex);
    UInt32 count = ++gPlugIn_RefCount;
    pthread_mutex_unlock(&gPlugIn_StateMutex);
    return count;
}

static ULONG PlugIn_Release(void* inDriver) {
    (void)inDriver;
    pthread_mutex_lock(&gPlugIn_StateMutex);
    UInt32 count = (gPlugIn_RefCount > 0) ? --gPlugIn_RefCount : 0;
    pthread_mutex_unlock(&gPlugIn_StateMutex);
    return count;
}

static OSStatus PlugIn_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    gPlugIn_Host = inHost;
    UpdateHostTicksPerFrame();
    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    return noErr;
}

static OSStatus PlugIn_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus PlugIn_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus PlugIn_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return noErr;
}

static OSStatus PlugIn_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return noErr;
}

static OSStatus PlugIn_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeInfo;
    if (inChangeAction != 0) {
        pthread_mutex_lock(&gPlugIn_StateMutex);
        gDevice_SampleRate = (Float64)inChangeAction;
        UpdateHostTicksPerFrame();
        pthread_mutex_unlock(&gPlugIn_StateMutex);
    }
    return noErr;
}

static OSStatus PlugIn_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return noErr;
}

#pragma mark - Helpers for Properties

static void FillStreamASBD(AudioStreamBasicDescription* outASBD, Float64 sampleRate) {
    memset(outASBD, 0, sizeof(AudioStreamBasicDescription));
    outASBD->mSampleRate       = sampleRate;
    outASBD->mFormatID         = kAudioFormatLinearPCM;
    outASBD->mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    outASBD->mBytesPerPacket   = sizeof(Float32) * kNumChannels;
    outASBD->mFramesPerPacket  = 1;
    outASBD->mBytesPerFrame    = sizeof(Float32) * kNumChannels;
    outASBD->mChannelsPerFrame = kNumChannels;
    outASBD->mBitsPerChannel   = 32;
}

static const Float64 kSupportedSampleRates[] = { 44100.0, 48000.0, 96000.0 };
static const UInt32  kNumSupportedSampleRates = sizeof(kSupportedSampleRates) / sizeof(Float64);

#pragma mark - Property Dispatch

static Boolean PlugIn_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inDriver; (void)inClientProcessID;
    if (inAddress == NULL) return false;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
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
                case kAudioObjectPropertyControlList:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kAudioDevicePropertyPreferredChannelLayout:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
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

        case kObjectID_Volume_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyDecibelRange:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Mute_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    return true;
                default:
                    return false;
            }
    }
    return false;
}

static OSStatus PlugIn_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    (void)inDriver; (void)inClientProcessID;
    if (inAddress == NULL || outIsSettable == NULL) return kAudioHardwareIllegalOperationError;
    *outIsSettable = false;

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        *outIsSettable = true;
    } else if ((inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) &&
               (inAddress->mSelector == kAudioStreamPropertyVirtualFormat || inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Volume_Output &&
               (inAddress->mSelector == kAudioLevelControlPropertyScalarValue || inAddress->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Mute_Output && inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        *outIsSettable = true;
    }
    return noErr;
}

static OSStatus PlugIn_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || outDataSize == NULL) return kAudioHardwareIllegalOperationError;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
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
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64); return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = sizeof(AudioValueRange) * kNumSupportedSampleRates; return noErr;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        *outDataSize = sizeof(AudioObjectID) * 4;
                    } else {
                        *outDataSize = sizeof(AudioObjectID);
                    }
                    return noErr;
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        *outDataSize = sizeof(AudioObjectID) * 2;
                    } else {
                        *outDataSize = sizeof(AudioObjectID);
                    }
                    return noErr;
                case kAudioObjectPropertyControlList:
                    *outDataSize = sizeof(AudioObjectID) * 2; return noErr;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = sizeof(UInt32) * 2; return noErr;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = sizeof(AudioChannelLayout); return noErr;
            }
            break;

        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription); return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = sizeof(AudioStreamRangedDescription) * kNumSupportedSampleRates; return noErr;
            }
            break;

        case kObjectID_Volume_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyDecibelRange:
                    *outDataSize = sizeof(AudioValueRange); return noErr;
            }
            break;

        case kObjectID_Mute_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    *outDataSize = sizeof(UInt32); return noErr;
            }
            break;
    }

    return kAudioHardwareUnknownPropertyError;
}

static OSStatus PlugIn_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || outDataSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFSTR(kDevice_Manufacturer);
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFSTR("");
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID) || inQualifierDataSize < sizeof(CFStringRef) || inQualifierData == NULL) {
                        return kAudioHardwareBadPropertySizeError;
                    }
                    CFStringRef uid = *(const CFStringRef*)inQualifierData;
                    *(AudioObjectID*)outData = (uid && CFEqual(uid, CFSTR(kDevice_UID))) ? kObjectID_Device : kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                }
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyName:
                    *(CFStringRef*)outData = CFSTR(kDevice_Name);
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioObjectPropertyManufacturer:
                    *(CFStringRef*)outData = CFSTR(kDevice_Manufacturer);
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyDeviceUID:
                    *(CFStringRef*)outData = CFSTR(kDevice_UID);
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyModelUID:
                    *(CFStringRef*)outData = CFSTR(kDevice_ModelUID);
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyTransportType:
                    *(UInt32*)outData = kAudioDeviceTransportTypeVirtual;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioDevicePropertyClockDomain:
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyDeviceIsAlive:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyDeviceIsRunning:
                    *(UInt32*)outData = (atomic_load(&gDevice_IOIsRunning) > 0) ? 1 : 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    *(UInt32*)outData = kZeroTimeStampPeriod;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyNominalSampleRate:
                    *(Float64*)outData = gDevice_SampleRate;
                    *outDataSize = sizeof(Float64); return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    UInt32 maxItems = inDataSize / sizeof(AudioValueRange);
                    UInt32 count = (maxItems < kNumSupportedSampleRates) ? maxItems : kNumSupportedSampleRates;
                    AudioValueRange* ranges = (AudioValueRange*)outData;
                    for (UInt32 i = 0; i < count; ++i) {
                        ranges[i].mMinimum = kSupportedSampleRates[i];
                        ranges[i].mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = count * sizeof(AudioValueRange);
                    return noErr;
                }
                case kAudioObjectPropertyOwnedObjects: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        AudioObjectID items[4] = { kObjectID_Stream_Input, kObjectID_Stream_Output, kObjectID_Volume_Output, kObjectID_Mute_Output };
                        UInt32 toCopy = (inDataSize < sizeof(items)) ? inDataSize : sizeof(items);
                        memcpy(outData, items, toCopy);
                        *outDataSize = toCopy;
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *(AudioObjectID*)outData = kObjectID_Stream_Input;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *(AudioObjectID*)outData = kObjectID_Stream_Output;
                        *outDataSize = sizeof(AudioObjectID);
                    }
                    return noErr;
                }
                case kAudioDevicePropertyStreams: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        AudioObjectID items[2] = { kObjectID_Stream_Input, kObjectID_Stream_Output };
                        UInt32 toCopy = (inDataSize < sizeof(items)) ? inDataSize : sizeof(items);
                        memcpy(outData, items, toCopy);
                        *outDataSize = toCopy;
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *(AudioObjectID*)outData = kObjectID_Stream_Input;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *(AudioObjectID*)outData = kObjectID_Stream_Output;
                        *outDataSize = sizeof(AudioObjectID);
                    }
                    return noErr;
                }
                case kAudioObjectPropertyControlList: {
                    AudioObjectID items[2] = { kObjectID_Volume_Output, kObjectID_Mute_Output };
                    UInt32 toCopy = (inDataSize < sizeof(items)) ? inDataSize : sizeof(items);
                    memcpy(outData, items, toCopy);
                    *outDataSize = toCopy;
                    return noErr;
                }
                case kAudioDevicePropertyPreferredChannelsForStereo: {
                    UInt32* ch = (UInt32*)outData;
                    ch[0] = 1;
                    ch[1] = 2;
                    *outDataSize = sizeof(UInt32) * 2;
                    return noErr;
                }
                case kAudioDevicePropertyPreferredChannelLayout:
                    if (inDataSize < sizeof(AudioChannelLayout)) return kAudioHardwareBadPropertySizeError;
                    Fill714ChannelLayout((AudioChannelLayout*)outData);
                    *outDataSize = sizeof(AudioChannelLayout);
                    return noErr;
            }
            break;

        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output: {
            bool isInput = (inObjectID == kObjectID_Stream_Input);
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioStreamPropertyIsActive:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyDirection:
                    *(UInt32*)outData = isInput ? 1 : 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyTerminalType:
                    *(UInt32*)outData = isInput ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyStartingChannel:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyLatency:
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                    FillStreamASBD((AudioStreamBasicDescription*)outData, gDevice_SampleRate);
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    UInt32 maxItems = inDataSize / sizeof(AudioStreamRangedDescription);
                    UInt32 count = (maxItems < kNumSupportedSampleRates) ? maxItems : kNumSupportedSampleRates;
                    AudioStreamRangedDescription* descs = (AudioStreamRangedDescription*)outData;
                    for (UInt32 i = 0; i < count; ++i) {
                        FillStreamASBD(&descs[i].mFormat, kSupportedSampleRates[i]);
                        descs[i].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                        descs[i].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = count * sizeof(AudioStreamRangedDescription);
                    return noErr;
                }
            }
            break;
        }

        case kObjectID_Volume_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioLevelControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioVolumeControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioControlPropertyScope:
                    *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope); return noErr;
                case kAudioControlPropertyElement:
                    *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement); return noErr;
                case kAudioLevelControlPropertyScalarValue:
                    *(Float32*)outData = gVolume_Output;
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyDecibelValue:
                    *(Float32*)outData = (gVolume_Output <= 0.0001f) ? -96.0f : (20.0f * log10f(gVolume_Output));
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyDecibelRange: {
                    AudioValueRange range = { -96.0, 0.0 };
                    *(AudioValueRange*)outData = range;
                    *outDataSize = sizeof(AudioValueRange); return noErr;
                }
                case kAudioLevelControlPropertyConvertScalarToDecibels: {
                    Float32 s = *(Float32*)outData;
                    *(Float32*)outData = (s <= 0.0001f) ? -96.0f : (20.0f * log10f(s));
                    *outDataSize = sizeof(Float32); return noErr;
                }
                case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                    Float32 db = *(Float32*)outData;
                    *(Float32*)outData = (db <= -96.0f) ? 0.0f : powf(10.0f, db / 20.0f);
                    *outDataSize = sizeof(Float32); return noErr;
                }
            }
            break;

        case kObjectID_Mute_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioBooleanControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioMuteControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioControlPropertyScope:
                    *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope); return noErr;
                case kAudioControlPropertyElement:
                    *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement); return noErr;
                case kAudioBooleanControlPropertyValue:
                    *(UInt32*)outData = gMute_Output;
                    *outDataSize = sizeof(UInt32); return noErr;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus PlugIn_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || inData == NULL) return kAudioHardwareIllegalOperationError;

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 reqRate = *(const Float64*)inData;
        bool valid = false;
        for (UInt32 i = 0; i < kNumSupportedSampleRates; ++i) {
            if (kSupportedSampleRates[i] == reqRate) { valid = true; break; }
        }
        if (!valid) return kAudioHardwareUnsupportedOperationError;
        if (reqRate != gDevice_SampleRate && gPlugIn_Host != NULL) {
            gPlugIn_Host->RequestDeviceConfigurationChange(gPlugIn_Host, kObjectID_Device, (UInt64)reqRate, NULL);
        }
        return noErr;
    }

    if ((inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) &&
        (inAddress->mSelector == kAudioStreamPropertyVirtualFormat || inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription* asbd = (const AudioStreamBasicDescription*)inData;
        if (asbd->mChannelsPerFrame != kNumChannels || asbd->mFormatID != kAudioFormatLinearPCM) {
            return kAudioDeviceUnsupportedFormatError;
        }
        if (asbd->mSampleRate != gDevice_SampleRate && gPlugIn_Host != NULL) {
            gPlugIn_Host->RequestDeviceConfigurationChange(gPlugIn_Host, kObjectID_Device, (UInt64)asbd->mSampleRate, NULL);
        }
        return noErr;
    }

    if (inObjectID == kObjectID_Volume_Output) {
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
            Float32 v = *(const Float32*)inData;
            gVolume_Output = (v < 0.0f) ? 0.0f : ((v > 1.0f) ? 1.0f : v);
            return noErr;
        } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
            Float32 db = *(const Float32*)inData;
            gVolume_Output = (db <= -96.0f) ? 0.0f : ((db >= 0.0f) ? 1.0f : powf(10.0f, db / 20.0f));
            return noErr;
        }
    }

    if (inObjectID == kObjectID_Mute_Output && inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        gMute_Output = *(const UInt32*)inData ? 1 : 0;
        return noErr;
    }

    return kAudioHardwareUnknownPropertyError;
}

#pragma mark - IO Operations

static OSStatus PlugIn_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    UInt32 prev = atomic_fetch_add(&gDevice_IOIsRunning, 1);
    if (prev == 0) {
        gDevice_NumberTimeStamps = 0;
        gDevice_AnchorHostTime = mach_absolute_time();
        atomic_store(&gRingWriteFrame, 0);
        atomic_store(&gRingReadFrame, 0);
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
    }
    return noErr;
}

static OSStatus PlugIn_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    UInt32 prev = atomic_load(&gDevice_IOIsRunning);
    if (prev > 0) {
        atomic_fetch_sub(&gDevice_IOIsRunning, 1);
    }
    return noErr;
}

static OSStatus PlugIn_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    UInt64 currentHostTime = mach_absolute_time();
    Float64 ticksPerPeriod = gDevice_HostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 nextHostTime = gDevice_AnchorHostTime + (UInt64)((Float64)(gDevice_NumberTimeStamps + 1) * ticksPerPeriod);
    if (nextHostTime <= currentHostTime) {
        gDevice_NumberTimeStamps++;
    }
    *outSampleTime = (Float64)(gDevice_NumberTimeStamps * kZeroTimeStampPeriod);
    *outHostTime = gDevice_AnchorHostTime + (UInt64)((Float64)gDevice_NumberTimeStamps * ticksPerPeriod);
    *outSeed = 1;
    return noErr;
}

static OSStatus PlugIn_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    bool willDo = (inOperationID == kAudioServerPlugInIOOperationWriteMix || inOperationID == kAudioServerPlugInIOOperationReadInput);
    if (outWillDo) *outWillDo = willDo;
    if (outWillDoInPlace) *outWillDoInPlace = true;
    return noErr;
}

static OSStatus PlugIn_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}

static OSStatus PlugIn_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inDriver; (void)inDeviceObjectID; (void)inStreamObjectID; (void)inClientID; (void)inIOCycleInfo; (void)ioSecondaryBuffer;
    if (ioMainBuffer == NULL || inIOBufferFrameSize == 0) return noErr;

    Float32* samples = (Float32*)ioMainBuffer;
    UInt64 ringMask = kRingBufferFrames - 1;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        UInt64 startFrame = atomic_load(&gRingWriteFrame);
        Float32 gain = gMute_Output ? 0.0f : gVolume_Output;
        for (UInt32 f = 0; f < inIOBufferFrameSize; ++f) {
            UInt64 idx = ((startFrame + f) & ringMask) * kNumChannels;
            UInt32 srcIdx = f * kNumChannels;
            for (UInt32 c = 0; c < kNumChannels; ++c) {
                gRingBuffer[idx + c] = samples[srcIdx + c] * gain;
            }
        }
        atomic_store(&gRingWriteFrame, startFrame + inIOBufferFrameSize);
    } else if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        UInt64 w = atomic_load(&gRingWriteFrame);
        UInt64 r = atomic_load(&gRingReadFrame);
        if (w < r + inIOBufferFrameSize) {
            // Not enough new data written yet; output silence
            memset(samples, 0, sizeof(Float32) * inIOBufferFrameSize * kNumChannels);
            return noErr;
        }
        if (w - r > (kRingBufferFrames - inIOBufferFrameSize)) {
            r = w - inIOBufferFrameSize;
        }
        for (UInt32 f = 0; f < inIOBufferFrameSize; ++f) {
            UInt64 idx = ((r + f) & ringMask) * kNumChannels;
            UInt32 dstIdx = f * kNumChannels;
            for (UInt32 c = 0; c < kNumChannels; ++c) {
                samples[dstIdx + c] = gRingBuffer[idx + c];
            }
        }
        atomic_store(&gRingReadFrame, r + inIOBufferFrameSize);
    }
    return noErr;
}

static OSStatus PlugIn_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}
