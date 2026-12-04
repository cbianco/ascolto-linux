#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#include <AudioToolbox/AudioQueue.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <stdatomic.h>
#include <CoreAudio/HostTime.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "ascolto.h"

#define NUM_AQ_BUFFERS 3
#define AQ_BUFFER_SAMPLES 3200 /* 200 ms @ 16 kHz */
#define CAP_RING_CAPACITY (ASCOLTO_SAMPLE_RATE * 30) /* 30 seconds ring buffer per channel */

/* Permission callbacks can outlive a capture controller. Keep their state at
   process scope and never let a callback dereference a stopped controller. */
static _Atomic bool mic_permission_pending;
static _Atomic bool tap_audio_observed;
/* Audio seen in an earlier call: the grant cannot be read without sound. */
static _Atomic bool tap_audio_remembered;

/* Record the exact HAL operation that stalls, without holding a log/file lock. */
#define TRACE_HAL(status, operation) do { \
    CFAbsoluteTime hal_started = CFAbsoluteTimeGetCurrent(); \
    ascolto_diagnostic("HAL begin %s", #operation); \
    (status) = (operation); \
    ascolto_diagnostic("HAL end %s status=%d duration_ms=%.0f", #operation, (int)(status), \
                      (CFAbsoluteTimeGetCurrent() - hal_started) * 1000.0); \
} while (0)

typedef struct ascolto_macos_capture_s ascolto_macos_capture_t;

typedef struct {
    ascolto_live_app_t* app;
    ascolto_macos_capture_t* cap;
    ascolto_channel_t channel;
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[NUM_AQ_BUFFERS];
    _Atomic bool running;
} aq_stream_t;

/* Pure CoreAudio System Output Tap (NO ScreenCaptureKit, NO Screen Sharing indicator!) */
typedef struct {
    ascolto_live_app_t* app;
    ascolto_macos_capture_t* cap;
    AudioObjectID tap_id;
    AudioDeviceID agg_device_id;
    AudioDeviceIOProcID io_proc_id;
    /* Written by the start path and the aggregate rate listener, read by the IOProc. */
    _Atomic double tap_sample_rate;
    double resample_phase;
    uint32_t tap_channels;
    /* Retained AudioObjectPropertyListenerBlock; a plain pointer keeps the struct memset-safe. */
    void* rate_listener;
    _Atomic bool running;
} ca_sys_tap_t;

struct ascolto_macos_capture_s {
    ascolto_live_app_t* app;
    aq_stream_t mic_stream;
    ca_sys_tap_t sys_tap;

    pthread_mutex_t stream_lock;
    uint64_t suspended_generation;
    pthread_mutex_t ring_lock;
    pthread_cond_t ring_cond;
    ascolto_capture_buffer_t* buffer;
    uint64_t capture_epoch_ns;
    bool uses_process_tap;
    float session_sys_peak;
    int64_t session_peak_frames;
    bool producers_stopped;
    bool session_draining;
    bool worker_busy;

    pthread_t monitor_thread;
    pthread_t worker_thread;
    _Atomic bool stop_requested;
    CFAbsoluteTime permission_wait_started;
    CFAbsoluteTime permission_checked;
    ascolto_permission_state_t microphone_permission;
    ascolto_permission_state_t audio_capture_permission;
    ascolto_permission_state_t calendar_permission;
};

static bool capture_permissions_ready(ascolto_macos_capture_t* cap) {
    /* Exercise stopping while a consent dialog is still outstanding without
       resetting the user's macOS privacy settings. */
    const char* delay_env = getenv("ASCOLTO_CAPTURE_TEST_PERMISSION_DELAY_MS");
    int delay_ms = delay_env ? atoi(delay_env) : 0;
    if (delay_ms > 0 && delay_ms <= 10000) {
        if (cap->permission_wait_started == 0) {
            cap->permission_wait_started = CFAbsoluteTimeGetCurrent();
            ascolto_diagnostic("Capture waiting for permission test delay");
        }
        if ((CFAbsoluteTimeGetCurrent() - cap->permission_wait_started) * 1000.0 < delay_ms)
            return false;
    }

    if (atomic_load(&mic_permission_pending)) return false;
    AVAuthorizationStatus authorization = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (authorization != AVAuthorizationStatusNotDetermined) return true;

    bool expected = false;
    if (atomic_compare_exchange_strong(&mic_permission_pending, &expected, true)) {
        ascolto_diagnostic("Capture waiting for microphone permission");
        dispatch_async(dispatch_get_main_queue(), ^{
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
                ascolto_diagnostic("Microphone permission completed granted=%d", granted);
                atomic_store(&mic_permission_pending, false);
            }];
        });
    }
    return false;
}

static int64_t timestamp_sample(ascolto_macos_capture_t* cap, const AudioTimeStamp* timestamp) {
    if (!timestamp || !(timestamp->mFlags & kAudioTimeStampHostTimeValid)) return -1;
    uint64_t ns = AudioConvertHostTimeToNanos(timestamp->mHostTime);
    double delta = ns >= cap->capture_epoch_ns ? (double)(ns - cap->capture_epoch_ns)
                                              : -(double)(cap->capture_epoch_ns - ns);
    int64_t sample = (int64_t)llround(delta * ASCOLTO_SAMPLE_RATE / 1e9);
    return sample >= 0 ? sample : 0;
}

static void ring_push_samples(ascolto_macos_capture_t* cap, ascolto_channel_t channel,
                              const float* samples, int num_samples, int64_t start_sample) {
    if (!cap || !samples || num_samples <= 0) return;
    pthread_mutex_lock(&cap->ring_lock);
    ascolto_capture_buffer_push(cap->buffer, channel, samples, num_samples, start_sample);
    pthread_cond_signal(&cap->ring_cond);
    pthread_mutex_unlock(&cap->ring_lock);
}

static void capture_pause_hook(void* context, bool paused) {
    ascolto_macos_capture_t* cap = (ascolto_macos_capture_t*)context;
    if (!cap || !cap->buffer) return;
    pthread_mutex_lock(&cap->ring_lock);
    ascolto_capture_buffer_set_paused(cap->buffer, paused);
    pthread_mutex_unlock(&cap->ring_lock);
}

static void ring_reset(ascolto_macos_capture_t* cap, bool uses_process_tap) {
    pthread_mutex_lock(&cap->ring_lock);
    ascolto_capture_buffer_reset(cap->buffer);
    cap->uses_process_tap = uses_process_tap;
    cap->session_sys_peak = 0;
    cap->session_peak_frames = 0;
    if (uses_process_tap) atomic_store(&tap_audio_observed, false);
    cap->capture_epoch_ns = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime());
    pthread_mutex_unlock(&cap->ring_lock);
}

static OSStatus sys_tap_io_proc(
    AudioObjectID inDevice,
    const AudioTimeStamp* inNow,
    const AudioBufferList* inInputData,
    const AudioTimeStamp* inInputTime,
    AudioBufferList* outOutputData,
    const AudioTimeStamp* inOutputTime,
    void* inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)outOutputData;
    (void)inOutputTime;

    ca_sys_tap_t* tap = (ca_sys_tap_t*)inClientData;
    if (!tap || !tap->running || !tap->app || !inInputData || inInputData->mNumberBuffers == 0) {
        return noErr;
    }

    /* Never assume mBuffers[0]: an output device that also exposes input
       streams (headset, AirPods, USB interface) contributes its own buffers
       before the tap, and a headset can add them mid-call. The single tap is
       always appended last. */
    const AudioBuffer* buf = &inInputData->mBuffers[inInputData->mNumberBuffers - 1];
    if (!buf->mData || buf->mDataByteSize == 0) return noErr;

    uint32_t n_ch = (buf->mNumberChannels > 0) ? buf->mNumberChannels : 1;
    int total_floats = (int)(buf->mDataByteSize / sizeof(float));
    int in_frames = total_floats / (int)n_ch;
    if (in_frames <= 0) return noErr;

    const float* src = (const float*)buf->mData;
    double sr = atomic_load(&tap->tap_sample_rate);
    if (!(sr >= 8000.0)) sr = 48000.0;
    double ratio = sr / (double)ASCOLTO_SAMPLE_RATE;

    float out_16k[2048];
    int out_frames = 0;
    double pos = tap->resample_phase;

    int64_t start_sample = timestamp_sample(tap->cap, inInputTime);
    if (start_sample >= 0) start_sample += (int64_t)llround(pos / ratio);
    while (pos < (double)in_frames) {
        int s0 = (int)pos;
        int s1 = (int)(pos + ratio);
        if (s1 <= s0) s1 = s0 + 1;
        if (s1 > in_frames) s1 = in_frames;
        double acc = 0.0;
        int cnt = 0;
        for (int s = s0; s < s1; s++) {
            for (uint32_t c = 0; c < n_ch; c++) {
                acc += src[s * (int)n_ch + (int)c];
                cnt++;
            }
        }
        out_16k[out_frames++] = (cnt > 0) ? (float)(acc / (double)cnt) : 0.0f;
        pos += ratio;
        if (out_frames == 2048) {
            ring_push_samples(tap->cap, ASCOLTO_CHANNEL_SYS, out_16k, out_frames, start_sample);
            if (start_sample >= 0) start_sample += out_frames;
            out_frames = 0;
        }
    }
    tap->resample_phase = pos - (double)in_frames;
    if (tap->resample_phase < 0.0) tap->resample_phase = 0.0;

    if (out_frames > 0) {
        ring_push_samples(tap->cap, ASCOLTO_CHANNEL_SYS, out_16k, out_frames, start_sample);
    }

    return noErr;
}

/* Count the input buffers a sub-device contributes to the aggregate; the tap
   buffer follows them. Zero when the query fails or the device has no input. */
static uint32_t sub_device_input_buffers(AudioDeviceID device) {
    if (device == kAudioObjectUnknown) return 0;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioObjectPropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &addr, 0, NULL, &size) != noErr) return 0;
    if (size < sizeof(AudioBufferList)) return 0;
    AudioBufferList* list = (AudioBufferList*)malloc(size);
    if (!list) return 0;
    uint32_t count = 0;
    if (AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, list) == noErr) {
        count = (uint32_t)list->mNumberBuffers;
    }
    free(list);
    return count;
}

static AudioDeviceID device_id_for_uid(NSString* uid) {
    if (uid.length == 0) return kAudioObjectUnknown;
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    CFStringRef cf_uid = (__bridge CFStringRef)uid;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, sizeof(cf_uid), &cf_uid,
                                   &size, &device) != noErr) {
        return kAudioObjectUnknown;
    }
    return device;
}

static double aggregate_nominal_rate(AudioDeviceID device) {
    double rate = 0.0;
    UInt32 size = sizeof(rate);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, &rate) != noErr) return 0.0;
    return rate;
}

static dispatch_queue_t rate_listener_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.cristianbianco.ascolto.tap-rate", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void remove_rate_listener(ca_sys_tap_t* tap) {
    if (!tap->rate_listener || tap->agg_device_id == kAudioObjectUnknown) return;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectRemovePropertyListenerBlock(tap->agg_device_id, &addr, rate_listener_queue(),
                                           (__bridge AudioObjectPropertyListenerBlock)tap->rate_listener);
    /* Wait for a listener already queued so it never outlives the aggregate. */
    dispatch_sync(rate_listener_queue(), ^{});
    CFBridgingRelease(tap->rate_listener);
    tap->rate_listener = NULL;
}

static int start_ca_sys_tap(ca_sys_tap_t* tap, ascolto_live_app_t* app, ascolto_macos_capture_t* cap) {
    if (!tap || tap->running) return 0;
    @autoreleasepool {
        memset(tap, 0, sizeof(*tap));
        tap->app = app;
        tap->cap = cap;
        tap->tap_id = kAudioObjectUnknown;
        tap->agg_device_id = kAudioObjectUnknown;
        tap->resample_phase = 0.0;

        /* Get Default Output Device UID so the aggregate clock locks onto the active speaker/headphone */
        AudioDeviceID def_out = kAudioObjectUnknown;
        UInt32 sz = sizeof(def_out);
        AudioObjectPropertyAddress out_addr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &out_addr, 0, NULL, &sz, &def_out);

        CFStringRef out_uid_ref = NULL;
        sz = sizeof(out_uid_ref);
        AudioObjectPropertyAddress uid_addr = {
            kAudioDevicePropertyDeviceUID,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectGetPropertyData(def_out, &uid_addr, 0, NULL, &sz, &out_uid_ref);
        NSString* out_uid = (__bridge_transfer NSString*)out_uid_ref;

        /* Deterministic regression hook for an input-capable sub-device; opt-in
           tests only. Keep the default output device in production. */
        NSString* sub_uid = out_uid;
        AudioDeviceID sub_device = def_out;
        const char* sub_uid_env = getenv("ASCOLTO_CAPTURE_TEST_TAP_SUBDEVICE_UID");
        if (sub_uid_env && sub_uid_env[0]) {
            NSString* override_uid = [NSString stringWithUTF8String:sub_uid_env];
            if (override_uid.length > 0) {
                sub_uid = override_uid;
                sub_device = device_id_for_uid(override_uid);
            }
        }

        /* Create CoreAudio Global Mono Tap (excludes nothing, captures all system output audio) */
        CATapDescription* desc = [[CATapDescription alloc] initMonoGlobalTapButExcludeProcesses:@[]];
        desc.UUID = [NSUUID UUID];
        desc.name = @"Ascolto System Call Audio Tap";
        desc.privateTap = YES;
        desc.muteBehavior = CATapUnmuted;

        OSStatus st;
        TRACE_HAL(st, AudioHardwareCreateProcessTap(desc, &tap->tap_id));
        if (st != noErr || tap->tap_id == kAudioObjectUnknown) {
            return -1;
        }

        AudioStreamBasicDescription tap_fmt = {0};
        sz = sizeof(tap_fmt);
        AudioObjectPropertyAddress fmt_addr = {
            kAudioTapPropertyFormat,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(tap->tap_id, &fmt_addr, 0, NULL, &sz, &tap_fmt) == noErr) {
            tap->tap_sample_rate = tap_fmt.mSampleRate;
            tap->tap_channels = tap_fmt.mChannelsPerFrame;
        } else {
            tap->tap_sample_rate = 48000.0;
            tap->tap_channels = 1;
        }

        NSString* agg_uid = [NSString stringWithFormat:@"com.cristianbianco.ascolto.tap.%@", [[NSUUID UUID] UUIDString]];
        NSMutableDictionary* agg_dict = [NSMutableDictionary dictionaryWithDictionary:@{
            @kAudioAggregateDeviceNameKey: @"Ascolto System Audio Tap",
            @kAudioAggregateDeviceUIDKey: agg_uid,
            @kAudioAggregateDeviceIsPrivateKey: @YES,
            @kAudioAggregateDeviceIsStackedKey: @NO,
            @kAudioAggregateDeviceTapAutoStartKey: @YES,
            @kAudioAggregateDeviceTapListKey: @[
                @{
                    @kAudioSubTapUIDKey: [desc.UUID UUIDString],
                    @kAudioSubTapDriftCompensationKey: @YES
                }
            ]
        }];
        if (sub_uid) {
            agg_dict[@kAudioAggregateDeviceMainSubDeviceKey] = sub_uid;
            agg_dict[@kAudioAggregateDeviceSubDeviceListKey] = @[
                @{ @kAudioSubDeviceUIDKey: sub_uid }
            ];
        }

        TRACE_HAL(st, AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg_dict, &tap->agg_device_id));
        if (st != noErr || tap->agg_device_id == kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tap->tap_id);
            tap->tap_id = kAudioObjectUnknown;
            return -2;
        }

        uint32_t sub_input_buffers = sub_device_input_buffers(sub_device);

        /* Resample from the rate the aggregate actually runs at: a headset in
           call mode can run at 16/24 kHz while the tap format still says 48 kHz,
           and it can switch rate when the call starts after recording. */
        double format_rate = atomic_load(&tap->tap_sample_rate);
        AudioDeviceID agg_device = tap->agg_device_id;
        double aggregate_rate = aggregate_nominal_rate(agg_device);
        if (aggregate_rate >= 8000.0) {
            atomic_store(&tap->tap_sample_rate, aggregate_rate);
        } else if (!(format_rate >= 8000.0)) {
            atomic_store(&tap->tap_sample_rate, 48000.0);
        }
        AudioObjectPropertyAddress rate_addr = {
            kAudioDevicePropertyNominalSampleRate,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectPropertyListenerBlock listener = ^(UInt32 count, const AudioObjectPropertyAddress* addresses) {
            (void)count;
            (void)addresses;
            double rate = aggregate_nominal_rate(agg_device);
            if (rate >= 8000.0) {
                atomic_store(&tap->tap_sample_rate, rate);
                ascolto_diagnostic("sys tap aggregate_rate changed to %.0f", rate);
            }
        };
        if (AudioObjectAddPropertyListenerBlock(agg_device, &rate_addr, rate_listener_queue(), listener) == noErr) {
            tap->rate_listener = (void*)CFBridgingRetain(listener);
        }
        ascolto_diagnostic("sys tap layout sub_input_buffers=%u tap_buffer=%u tap_format_rate=%.0f aggregate_rate=%.0f channels=%u",
                           (unsigned)sub_input_buffers, (unsigned)sub_input_buffers,
                           format_rate, aggregate_rate, (unsigned)tap->tap_channels);

        TRACE_HAL(st, AudioDeviceCreateIOProcID(tap->agg_device_id, sys_tap_io_proc, tap, &tap->io_proc_id));
        if (st != noErr) {
            remove_rate_listener(tap);
            AudioHardwareDestroyAggregateDevice(tap->agg_device_id);
            AudioHardwareDestroyProcessTap(tap->tap_id);
            tap->agg_device_id = kAudioObjectUnknown;
            tap->tap_id = kAudioObjectUnknown;
            return -3;
        }

        tap->running = true;
        TRACE_HAL(st, AudioDeviceStart(tap->agg_device_id, tap->io_proc_id));
        if (st != noErr) {
            tap->running = false;
            AudioDeviceDestroyIOProcID(tap->agg_device_id, tap->io_proc_id);
            remove_rate_listener(tap);
            AudioHardwareDestroyAggregateDevice(tap->agg_device_id);
            AudioHardwareDestroyProcessTap(tap->tap_id);
            tap->io_proc_id = NULL;
            tap->agg_device_id = kAudioObjectUnknown;
            tap->tap_id = kAudioObjectUnknown;
            return -4;
        }

        return 0;
    }
}

static void stop_ca_sys_tap(ca_sys_tap_t* tap) {
    if (!tap || !tap->running) return;
    tap->running = false;
    OSStatus status;
    if (tap->agg_device_id != kAudioObjectUnknown && tap->io_proc_id != NULL) {
        TRACE_HAL(status, AudioDeviceStop(tap->agg_device_id, tap->io_proc_id));
        TRACE_HAL(status, AudioDeviceDestroyIOProcID(tap->agg_device_id, tap->io_proc_id));
        tap->io_proc_id = NULL;
    }
    remove_rate_listener(tap);
    if (tap->agg_device_id != kAudioObjectUnknown) {
        TRACE_HAL(status, AudioHardwareDestroyAggregateDevice(tap->agg_device_id));
        tap->agg_device_id = kAudioObjectUnknown;
    }
    if (tap->tap_id != kAudioObjectUnknown) {
        TRACE_HAL(status, AudioHardwareDestroyProcessTap(tap->tap_id));
        tap->tap_id = kAudioObjectUnknown;
    }
}

/* macOS has no public query for system audio access and a denied tap only
   delivers silence. TCC's preflight reads the switch in System Settings
   without prompting; it is private, so it is loaded at run time and the
   heard-audio evidence remains the fallback. Returns -1 when unavailable. */
static int tcc_audio_capture_preflight(void) {
    static dispatch_once_t once;
    static int (*preflight)(CFStringRef, CFDictionaryRef);
    dispatch_once(&once, ^{
        void* tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_LAZY);
        if (tcc) preflight = (int (*)(CFStringRef, CFDictionaryRef))dlsym(tcc, "TCCAccessPreflight");
    });
    return preflight ? preflight(CFSTR("kTCCServiceAudioCapture"), NULL) : -1;
}

ascolto_permission_state_t ascolto_macos_audio_capture_permission_state(void) {
    if (atomic_load(&tap_audio_observed)) return ASCOLTO_PERMISSION_GRANTED;
    switch (tcc_audio_capture_preflight()) {
        case 0: return ASCOLTO_PERMISSION_GRANTED;
        case 1: return ASCOLTO_PERMISSION_DENIED;
        case 2: return ASCOLTO_PERMISSION_NOT_DETERMINED;
        default: break;
    }
    return atomic_load(&tap_audio_remembered) ? ASCOLTO_PERMISSION_GRANTED
                                              : ASCOLTO_PERMISSION_NOT_DETERMINED;
}

bool ascolto_macos_audio_capture_observed(void) {
    return atomic_load(&tap_audio_observed);
}

void ascolto_macos_remember_audio_capture_permission(bool granted) {
    atomic_store(&tap_audio_remembered, granted);
}

bool ascolto_macos_request_audio_capture_permission(void) {
    /* Starting the aggregate device requests audio-only access. The temporary
       tap has no capture context, so its I/O callback discards every buffer. */
    ca_sys_tap_t tap = {0};
    if (start_ca_sys_tap(&tap, NULL, NULL) != 0) return false;
    stop_ca_sys_tap(&tap);
    return true;
}


static void aq_input_callback(
    void* inUserData,
    AudioQueueRef inAQ,
    AudioQueueBufferRef inBuffer,
    const AudioTimeStamp* inStartTime,
    UInt32 inNumberPacketDescriptions,
    const AudioStreamPacketDescription* inPacketDescs
) {
    (void)inNumberPacketDescriptions;
    (void)inPacketDescs;

    aq_stream_t* st = (aq_stream_t*)inUserData;
    if (!st || !st->running || !st->app || !st->cap) return;

    int num_samples = (int)(inBuffer->mAudioDataByteSize / sizeof(float));
    const float* pcm = (const float*)inBuffer->mAudioData;
    if (num_samples > 0 && pcm) {
        ring_push_samples(st->cap, st->channel, pcm, num_samples, timestamp_sample(st->cap, inStartTime));
    }

    if (st->running) {
        AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
    }
}

static CFStringRef copy_device_uid(AudioDeviceID dev_id) {
    if (dev_id == 0 || dev_id == kAudioObjectUnknown) return NULL;
    CFStringRef uid = NULL;
    UInt32 sz = sizeof(uid);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &sz, &uid) == noErr) {
        return uid;
    }
    return NULL;
}

static int start_aq_stream(
    aq_stream_t* st,
    ascolto_live_app_t* app,
    ascolto_macos_capture_t* cap,
    ascolto_channel_t ch,
    AudioDeviceID dev_id
) {
    if (st->running) return 0;
    memset(st, 0, sizeof(*st));
    st->app = app;
    st->cap = cap;
    st->channel = ch;

    /* Deterministic regression hook for a slow hardware startup; opt-in tests only. */
    const char* delay_env = getenv("ASCOLTO_CAPTURE_TEST_START_DELAY_MS");
    int delay_ms = delay_env ? atoi(delay_env) : 0;
    if (ch == ASCOLTO_CHANNEL_MIC && delay_ms > 0 && delay_ms <= 10000) {
        usleep((useconds_t)delay_ms * 1000);
    }

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = (Float64)ASCOLTO_SAMPLE_RATE;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 32;
    fmt.mBytesPerPacket = sizeof(float);
    fmt.mBytesPerFrame = sizeof(float);

    OSStatus status;
    TRACE_HAL(status, AudioQueueNewInput(&fmt, aq_input_callback, st, NULL, kCFRunLoopCommonModes, 0, &st->queue));
    if (status != noErr || !st->queue) {
        return -1;
    }

    if (dev_id != 0 && dev_id != kAudioObjectUnknown) {
        CFStringRef uid = copy_device_uid(dev_id);
        if (uid) {
            AudioQueueSetProperty(st->queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
            CFRelease(uid);
        }
    }

    UInt32 buf_bytes = AQ_BUFFER_SAMPLES * sizeof(float);
    for (int i = 0; i < NUM_AQ_BUFFERS; i++) {
        AudioQueueAllocateBuffer(st->queue, buf_bytes, &st->buffers[i]);
        AudioQueueEnqueueBuffer(st->queue, st->buffers[i], 0, NULL);
    }

    st->running = true;
    TRACE_HAL(status, AudioQueueStart(st->queue, NULL));
    if (status != noErr) {
        st->running = false;
        AudioQueueDispose(st->queue, true);
        st->queue = NULL;
        return -2;
    }
    return 0;
}

static void stop_aq_stream(aq_stream_t* st) {
    if (!st || !st->running || !st->queue) return;
    st->running = false;
    OSStatus status;
    TRACE_HAL(status, AudioQueueStop(st->queue, true));
    TRACE_HAL(status, AudioQueueDispose(st->queue, true));
    st->queue = NULL;
}

static void* capture_worker_thread_fn(void* arg) {
    @autoreleasepool {
        ascolto_macos_capture_t* cap = arg;
        float sys_chunk[320], mic_chunk[320];
        double missing_since = 0;
        float sys_peak = 0;
        int peak_frames = 0;
        uint64_t measured_epoch = 0;
        for (;;) {
            pthread_mutex_lock(&cap->ring_lock);
            int n = 0;
            for (;;) {
                int m = ascolto_capture_buffer_available(cap->buffer, ASCOLTO_CHANNEL_MIC);
                int s = ascolto_capture_buffer_available(cap->buffer, ASCOLTO_CHANNEL_SYS);
                if (cap->producers_stopped && m == 0 && s == 0) {
                    pthread_mutex_unlock(&cap->ring_lock);
                    return NULL;
                }
                struct timespec monotonic;
                clock_gettime(CLOCK_MONOTONIC, &monotonic);
                double now = monotonic.tv_sec + monotonic.tv_nsec / 1e9;
                bool have_pair = m >= 320 && s >= 320;
                if (have_pair || (m == 0 && s == 0)) missing_since = 0;
                else if (missing_since == 0) missing_since = now;
                bool pad = cap->producers_stopped || cap->session_draining || (missing_since > 0 && now - missing_since >= 0.30);
                n = ascolto_capture_buffer_pop(cap->buffer, mic_chunk, sys_chunk, 320, pad);
                if (n > 0) break;
                struct timespec timeout;
                clock_gettime(CLOCK_REALTIME, &timeout);
                timeout.tv_nsec += 50000000;
                if (timeout.tv_nsec >= 1000000000) { timeout.tv_sec++; timeout.tv_nsec -= 1000000000; }
                pthread_cond_timedwait(&cap->ring_cond, &cap->ring_lock, &timeout);
            }
            cap->worker_busy = true;
            int64_t dropped = ascolto_capture_buffer_dropped(cap->buffer);
            int64_t padded_mic = ascolto_capture_buffer_padded(cap->buffer, ASCOLTO_CHANNEL_MIC);
            int64_t padded_sys = ascolto_capture_buffer_padded(cap->buffer, ASCOLTO_CHANNEL_SYS);
            bool uses_tap = cap->uses_process_tap;
            uint64_t epoch = cap->capture_epoch_ns;
            pthread_mutex_unlock(&cap->ring_lock);
            if (measured_epoch != epoch) {
                sys_peak = 0;
                peak_frames = 0;
                measured_epoch = epoch;
            }
            float chunk_peak = ascolto_audio_peak(sys_chunk, n);
            if (uses_tap && chunk_peak > 0) atomic_store(&tap_audio_observed, true);
            pthread_mutex_lock(&cap->app->lock);
            cap->app->sys_audio_permission_ok = atomic_load(&tap_audio_observed);
            cap->app->capture_dropped_samples = dropped;
            cap->app->capture_padded_samples[0] = padded_mic;
            cap->app->capture_padded_samples[1] = padded_sys;
            pthread_mutex_unlock(&cap->app->lock);
            sys_peak = fmaxf(sys_peak, chunk_peak);
            peak_frames += n;
            if (peak_frames >= 5 * ASCOLTO_SAMPLE_RATE) {
                ascolto_diagnostic("SYS capture peak=%.5f samples=%d", sys_peak, peak_frames);
                sys_peak = 0;
                peak_frames = 0;
            }
            /* Feed matching 20ms intervals, SYS first, outside the callback queue lock. */
            ascolto_live_app_feed_audio(cap->app, ASCOLTO_CHANNEL_SYS, sys_chunk, n);
            ascolto_live_app_feed_audio(cap->app, ASCOLTO_CHANNEL_MIC, mic_chunk, n);
            pthread_mutex_lock(&cap->ring_lock);
            if (cap->capture_epoch_ns == epoch) {
                cap->session_sys_peak = fmaxf(cap->session_sys_peak, chunk_peak);
                cap->session_peak_frames += n;
            }
            cap->worker_busy = false;
            pthread_cond_broadcast(&cap->ring_cond);
            pthread_mutex_unlock(&cap->ring_lock);
        }
    }
}

static void* capture_monitor_thread_fn(void* arg) {
    @autoreleasepool {
        ascolto_macos_capture_t* cap = (ascolto_macos_capture_t*)arg;
        ascolto_live_app_t* app = cap->app;

        while (!cap->stop_requested) {
            pthread_mutex_lock(&app->lock);
            uint32_t mic_dev = app->config.mic_device_id;
            pthread_mutex_unlock(&app->lock);
            ascolto_macos_device_info_t info;
            const char* dev_name = "Microfono di sistema";
            if (ascolto_macos_device_status(mic_dev, &info) == 0) {
                dev_name = info.device_name;
            }

            char in_apps[256] = {0};
            char out_apps[256] = {0};
            bool ext_mic_active = ascolto_macos_query_audio_apps(
                in_apps, sizeof(in_apps),
                out_apps, sizeof(out_apps)
            );

            ascolto_call_metadata_t meta;
            ascolto_macos_query_call_metadata(in_apps[0] ? in_apps : out_apps, &meta);

            CFAbsoluteTime permission_now = CFAbsoluteTimeGetCurrent();
            if (permission_now - cap->permission_checked >= 1.0) {
                cap->permission_checked = permission_now;
                cap->microphone_permission = ascolto_macos_microphone_permission_state();
                cap->audio_capture_permission = ascolto_macos_audio_capture_permission_state();
                cap->calendar_permission = ascolto_macos_calendar_permission_state();
            }

            pthread_mutex_lock(&app->lock);
            app->call_meta = meta;
            app->microphone_permission = cap->microphone_permission;
            app->audio_capture_permission = cap->audio_capture_permission;
            app->accessibility_permission = meta.ax_trusted ? ASCOLTO_PERMISSION_GRANTED
                                                             : ASCOLTO_PERMISSION_NOT_DETERMINED;
            app->calendar_permission = cap->calendar_permission;
            if (in_apps[0]) {
                snprintf(app->active_in_apps, sizeof(app->active_in_apps), "%s", in_apps);
            } else {
                snprintf(app->active_in_apps, sizeof(app->active_in_apps), "Nessuna");
            }
            if (out_apps[0]) {
                snprintf(app->active_out_apps, sizeof(app->active_out_apps), "%s", out_apps);
            } else if (!ext_mic_active) {
                snprintf(app->active_out_apps, sizeof(app->active_out_apps), "Nessuna");
            }
            pthread_mutex_unlock(&app->lock);

            ascolto_live_app_on_mic_hardware_change(app, ext_mic_active, dev_name);
            ascolto_live_app_publish_snapshot(app);

            pthread_mutex_lock(&app->lock);
            ascolto_app_state_t st = app->state;
            uint32_t cfg_mic = app->config.mic_device_id;
            uint64_t generation = app->session_generation;
            pthread_mutex_unlock(&app->lock);

            /* Do not start either producer while consent is unresolved. Starting
               the SYS tap during the MIC dialog can overlap HAL permission work
               with AudioQueueStart. Stop must remain independent of that dialog. */
            uint64_t observed_generation = generation;
            bool permissions_ready = st == ASCOLTO_STATE_RECORDING && capture_permissions_ready(cap);
            if (st == ASCOLTO_STATE_RECORDING && !permissions_ready) {
                usleep(250000);
                continue;
            }

            pthread_mutex_lock(&cap->stream_lock);
            /* Stop may have committed while metadata or permission was queried. */
            pthread_mutex_lock(&app->lock);
            st = app->state;
            generation = app->session_generation;
            pthread_mutex_unlock(&app->lock);
            if (st == ASCOLTO_STATE_RECORDING && permissions_ready && generation == observed_generation &&
                generation != cap->suspended_generation && !cap->stop_requested) {
                if (!cap->mic_stream.running && !cap->sys_tap.running) ring_reset(cap, true);
                AVAuthorizationStatus authorization = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
                /* Both producers share host timestamps; MIC can start before the SYS tap. */
                if (authorization == AVAuthorizationStatusAuthorized && !cap->mic_stream.running) {
                    fprintf(stderr, "[capture] Starting microphone\n");
                    int rc = start_aq_stream(&cap->mic_stream, app, cap, ASCOLTO_CHANNEL_MIC, (AudioDeviceID)cfg_mic);
                    fprintf(stderr, "[capture] Microphone start result: %d\n", rc);
                }
                /* SYS always comes from the process tap (docs/MACOS.md rule 1). */
                if (!cap->sys_tap.running) {
                    start_ca_sys_tap(&cap->sys_tap, app, cap);
                }
            } else if (st != ASCOLTO_STATE_RECORDING && st != ASCOLTO_STATE_STOPPING) {
                bool was_running = (cap->mic_stream.running || cap->sys_tap.running);
                if (cap->mic_stream.running) stop_aq_stream(&cap->mic_stream);
                if (cap->sys_tap.running) stop_ca_sys_tap(&cap->sys_tap);
                if (was_running) ring_reset(cap, true);
            }

            pthread_mutex_unlock(&cap->stream_lock);
            usleep(250000);
        }

        pthread_mutex_lock(&cap->stream_lock);
        stop_aq_stream(&cap->mic_stream);
        stop_ca_sys_tap(&cap->sys_tap);
        pthread_mutex_unlock(&cap->stream_lock);
    }
    return NULL;
}

ascolto_macos_capture_t* ascolto_macos_capture_start(ascolto_live_app_t* app) {
    if (!app) return NULL;
    ascolto_macos_capture_t* cap = (ascolto_macos_capture_t*)calloc(1, sizeof(ascolto_macos_capture_t));
    if (!cap) return NULL;
    cap->app = app;
    cap->stop_requested = false;
    pthread_mutex_init(&cap->stream_lock, NULL);
    pthread_mutex_init(&cap->ring_lock, NULL);
    pthread_cond_init(&cap->ring_cond, NULL);
    cap->buffer = ascolto_capture_buffer_create(CAP_RING_CAPACITY);
    if (!cap->buffer) {
        ascolto_capture_buffer_free(cap->buffer);
        pthread_cond_destroy(&cap->ring_cond);
        pthread_mutex_destroy(&cap->ring_lock);
        pthread_mutex_destroy(&cap->stream_lock);
        free(cap);
        return NULL;
    }

    if (pthread_create(&cap->worker_thread, NULL, capture_worker_thread_fn, cap) != 0) {
        ascolto_capture_buffer_free(cap->buffer);
        pthread_cond_destroy(&cap->ring_cond);
        pthread_mutex_destroy(&cap->ring_lock);
        pthread_mutex_destroy(&cap->stream_lock);
        free(cap);
        return NULL;
    }
    if (pthread_create(&cap->monitor_thread, NULL, capture_monitor_thread_fn, cap) != 0) {
        cap->stop_requested = true;
        pthread_mutex_lock(&cap->ring_lock);
        cap->producers_stopped = true;
        pthread_cond_broadcast(&cap->ring_cond);
        pthread_mutex_unlock(&cap->ring_lock);
        pthread_join(cap->worker_thread, NULL);
        ascolto_capture_buffer_free(cap->buffer);
        pthread_cond_destroy(&cap->ring_cond);
        pthread_mutex_destroy(&cap->ring_lock);
        pthread_mutex_destroy(&cap->stream_lock);
        free(cap);
        return NULL;
    }
    pthread_mutex_lock(&app->lock);
    app->capture = cap;
    app->capture_pause_hook = capture_pause_hook;
    app->capture_pause_context = cap;
    pthread_mutex_unlock(&app->lock);
    return cap;
}

void ascolto_macos_capture_stop(ascolto_macos_capture_t* cap) {
    if (!cap) return;
    cap->stop_requested = true;
    pthread_join(cap->monitor_thread, NULL);
    pthread_mutex_lock(&cap->ring_lock);
    cap->producers_stopped = true;
    pthread_cond_broadcast(&cap->ring_cond);
    pthread_mutex_unlock(&cap->ring_lock);
    pthread_join(cap->worker_thread, NULL);
    ascolto_capture_buffer_free(cap->buffer);
    pthread_cond_destroy(&cap->ring_cond);
    pthread_mutex_destroy(&cap->ring_lock);
    pthread_mutex_destroy(&cap->stream_lock);
    pthread_mutex_lock(&cap->app->lock);
    cap->app->capture = NULL;
    cap->app->capture_pause_hook = NULL;
    cap->app->capture_pause_context = NULL;
    pthread_mutex_unlock(&cap->app->lock);
    free(cap);
}

void ascolto_macos_capture_finish_session(ascolto_macos_capture_t* cap, uint64_t generation) {
    if (!cap) return;
    /* Stop producers, then let ASR finish the queued tail before files are closed. */
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    ascolto_diagnostic("Capture drain begin generation=%llu; waiting for stream lock", (unsigned long long)generation);
    pthread_mutex_lock(&cap->stream_lock);
    ascolto_diagnostic("Capture drain acquired stream lock duration_ms=%.0f", (CFAbsoluteTimeGetCurrent() - started) * 1000.0);
    pthread_mutex_lock(&cap->app->lock);
    bool current_stop = cap->app->session_generation == generation && cap->app->state == ASCOLTO_STATE_STOPPING;
    pthread_mutex_unlock(&cap->app->lock);
    if (!current_stop) {
        pthread_mutex_unlock(&cap->stream_lock);
        return;
    }
    cap->suspended_generation = generation;
    stop_aq_stream(&cap->mic_stream);
    stop_ca_sys_tap(&cap->sys_tap);
    pthread_mutex_unlock(&cap->stream_lock);
    pthread_mutex_lock(&cap->ring_lock);
    cap->session_draining = true;
    pthread_cond_broadcast(&cap->ring_cond);
    while (cap->worker_busy || ascolto_capture_buffer_available(cap->buffer, ASCOLTO_CHANNEL_MIC) > 0 ||
           ascolto_capture_buffer_available(cap->buffer, ASCOLTO_CHANNEL_SYS) > 0) {
        pthread_cond_wait(&cap->ring_cond, &cap->ring_lock);
    }
    cap->session_draining = false;
    float peak = cap->session_sys_peak;
    int64_t samples = cap->session_peak_frames;
    cap->session_sys_peak = 0;
    cap->session_peak_frames = 0;
    pthread_mutex_unlock(&cap->ring_lock);
    ascolto_diagnostic("SYS capture final peak=%.5f samples=%lld", peak, (long long)samples);
    ascolto_diagnostic("Capture drain end duration_ms=%.0f", (CFAbsoluteTimeGetCurrent() - started) * 1000.0);
}
