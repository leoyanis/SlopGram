#import "SGSound.h"
#import "SGRebind.h"
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import <os/lock.h>

// Originals, straight from AudioToolbox so a rewrite can never loop back into us
static OSStatus (*SGOrigNewOutput)(const AudioStreamBasicDescription *, AudioQueueOutputCallback, void *, CFRunLoopRef, CFStringRef, UInt32, AudioQueueRef *);
static OSStatus (*SGOrigSetParameter)(AudioQueueRef, AudioQueueParameterID, AudioQueueParameterValue);
static OSStatus (*SGOrigGetParameter)(AudioQueueRef, AudioQueueParameterID, AudioQueueParameterValue *);
static OSStatus (*SGOrigEnqueueWithParameters)(AudioQueueRef, AudioQueueBufferRef, UInt32, const AudioStreamPacketDescription *,
                                               UInt32, UInt32, UInt32, const AudioQueueParameterEvent *,
                                               const AudioTimeStamp *, AudioTimeStamp *);
static OSStatus (*SGOrigStart)(AudioQueueRef, const AudioTimeStamp *);
static OSStatus (*SGOrigDispose)(AudioQueueRef, Boolean);

// Output queues Instagram made, and the volume it wants for each. Touched from Instagram's audio
// threads, so only under the lock. Disposal takes the lock too, so a queue is never used after
// it's gone.
static os_unfair_lock SGLock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef SGQueues;   // AudioQueueRef -> wanted volume (float bits in a pointer)
static BOOL SGQuiet = NO;

static void *SGBox(float volume) {
    union { float f; uint32_t u; } v = { .f = volume };
    return (void *)(uintptr_t)v.u;
}

static float SGUnbox(const void *boxed) {
    union { float f; uint32_t u; } v = { .u = (uint32_t)(uintptr_t)boxed };
    return v.f;
}

static BOOL SGWanted(AudioQueueRef queue, float *wanted) {
    const void *value = NULL;
    if (!CFDictionaryGetValueIfPresent(SGQueues, queue, &value)) return NO;
    if (wanted) *wanted = SGUnbox(value);
    return YES;
}

static OSStatus SGNewOutput(const AudioStreamBasicDescription *format, AudioQueueOutputCallback callback, void *userData,
                            CFRunLoopRef runLoop, CFStringRef mode, UInt32 flags, AudioQueueRef *outQueue) {
    OSStatus status = SGOrigNewOutput(format, callback, userData, runLoop, mode, flags, outQueue);
    if (status == noErr && outQueue && *outQueue) {
        os_unfair_lock_lock(&SGLock);
        CFDictionarySetValue(SGQueues, *outQueue, SGBox(1.0));
        if (SGQuiet) SGOrigSetParameter(*outQueue, kAudioQueueParam_Volume, 0);
        os_unfair_lock_unlock(&SGLock);
    }
    return status;
}

static OSStatus SGSetParameter(AudioQueueRef queue, AudioQueueParameterID param, AudioQueueParameterValue value) {
    if (param != kAudioQueueParam_Volume) return SGOrigSetParameter(queue, param, value);
    os_unfair_lock_lock(&SGLock);
    BOOL tracked = SGWanted(queue, NULL);
    if (tracked) CFDictionarySetValue(SGQueues, queue, SGBox(value));
    OSStatus status = SGOrigSetParameter(queue, param, tracked && SGQuiet ? 0 : value);
    os_unfair_lock_unlock(&SGLock);
    return status;
}

// Instagram reading the volume back sees what it asked for, never our zero
static OSStatus SGGetParameter(AudioQueueRef queue, AudioQueueParameterID param, AudioQueueParameterValue *outValue) {
    OSStatus status = SGOrigGetParameter(queue, param, outValue);
    if (param == kAudioQueueParam_Volume && status == noErr && outValue) {
        os_unfair_lock_lock(&SGLock);
        float wanted;
        if (SGWanted(queue, &wanted)) *outValue = wanted;
        os_unfair_lock_unlock(&SGLock);
    }
    return status;
}

// A volume can also ride along with a buffer
static OSStatus SGEnqueueWithParameters(AudioQueueRef queue, AudioQueueBufferRef buffer, UInt32 numPacketDescs,
                                        const AudioStreamPacketDescription *packetDescs, UInt32 trimStart, UInt32 trimEnd,
                                        UInt32 numParams, const AudioQueueParameterEvent *params,
                                        const AudioTimeStamp *startTime, AudioTimeStamp *actualStartTime) {
    AudioQueueParameterEvent local[8];
    const AudioQueueParameterEvent *use = params;
    if (params && numParams > 0 && numParams <= 8) {
        os_unfair_lock_lock(&SGLock);
        BOOL tracked = SGWanted(queue, NULL);
        BOOL changed = NO;
        for (UInt32 i = 0; i < numParams; i++) {
            local[i] = params[i];
            if (tracked && params[i].mID == kAudioQueueParam_Volume) {
                CFDictionarySetValue(SGQueues, queue, SGBox(params[i].mValue));
                if (SGQuiet) {
                    local[i].mValue = 0;
                    changed = YES;
                }
            }
        }
        os_unfair_lock_unlock(&SGLock);
        if (changed) use = local;
    }
    return SGOrigEnqueueWithParameters(queue, buffer, numPacketDescs, packetDescs, trimStart, trimEnd, numParams, use,
                                       startTime, actualStartTime);
}

static OSStatus SGStart(AudioQueueRef queue, const AudioTimeStamp *startTime) {
    os_unfair_lock_lock(&SGLock);
    if (SGQuiet && SGWanted(queue, NULL)) SGOrigSetParameter(queue, kAudioQueueParam_Volume, 0);
    os_unfair_lock_unlock(&SGLock);
    return SGOrigStart(queue, startTime);
}

static OSStatus SGDispose(AudioQueueRef queue, Boolean immediate) {
    os_unfair_lock_lock(&SGLock);
    CFDictionaryRemoveValue(SGQueues, queue);
    os_unfair_lock_unlock(&SGLock);
    return SGOrigDispose(queue, immediate);
}

static void SGApply(const void *key, const void *value, void *context) {
    SGOrigSetParameter((AudioQueueRef)key, kAudioQueueParam_Volume, SGQuiet ? 0 : SGUnbox(value));
}

void SGSoundSetQuiet(BOOL quiet) {
    if (!SGQueues) return;
    os_unfair_lock_lock(&SGLock);
    if (quiet != SGQuiet) {
        SGQuiet = quiet;
        CFDictionaryApplyFunction(SGQueues, SGApply, NULL);
    }
    os_unfair_lock_unlock(&SGLock);
}

NSInteger SGSoundQueueCount(void) {
    if (!SGQueues) return 0;
    os_unfair_lock_lock(&SGLock);
    NSInteger count = CFDictionaryGetCount(SGQueues);
    os_unfair_lock_unlock(&SGLock);
    return count;
}

static void SGCountAudible(const void *key, const void *value, void *context) {
    AudioQueueParameterValue volume = 0;
    if (SGOrigGetParameter((AudioQueueRef)key, kAudioQueueParam_Volume, &volume) == noErr && volume > 0) {
        (*(NSInteger *)context)++;
    }
}

NSInteger SGSoundAudibleQueueCount(void) {
    if (!SGQueues) return 0;
    NSInteger audible = 0;
    os_unfair_lock_lock(&SGLock);
    CFDictionaryApplyFunction(SGQueues, SGCountAudible, &audible);
    os_unfair_lock_unlock(&SGLock);
    return audible;
}

float SGSoundActualVolume(void *queue) {
    AudioQueueParameterValue volume = -1;
    if (SGOrigGetParameter) SGOrigGetParameter((AudioQueueRef)queue, kAudioQueueParam_Volume, &volume);
    return volume;
}

void SGSoundInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SGOrigNewOutput = dlsym(RTLD_DEFAULT, "AudioQueueNewOutput");
        SGOrigSetParameter = dlsym(RTLD_DEFAULT, "AudioQueueSetParameter");
        SGOrigGetParameter = dlsym(RTLD_DEFAULT, "AudioQueueGetParameter");
        SGOrigEnqueueWithParameters = dlsym(RTLD_DEFAULT, "AudioQueueEnqueueBufferWithParameters");
        SGOrigStart = dlsym(RTLD_DEFAULT, "AudioQueueStart");
        SGOrigDispose = dlsym(RTLD_DEFAULT, "AudioQueueDispose");
        if (!SGOrigNewOutput || !SGOrigSetParameter || !SGOrigGetParameter || !SGOrigEnqueueWithParameters ||
            !SGOrigStart || !SGOrigDispose) return;

        SGQueues = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
        static const SGRebinding rebindings[] = {
            { "AudioQueueNewOutput", (void *)SGNewOutput },
            { "AudioQueueSetParameter", (void *)SGSetParameter },
            { "AudioQueueGetParameter", (void *)SGGetParameter },
            { "AudioQueueEnqueueBufferWithParameters", (void *)SGEnqueueWithParameters },
            { "AudioQueueStart", (void *)SGStart },
            { "AudioQueueDispose", (void *)SGDispose },
        };
        SGRebindSymbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));
    });
}

__attribute__((constructor)) static void SGSoundInit(void) {
    SGSoundInstall();
}
