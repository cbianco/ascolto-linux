#ifndef ASCOLTO_H
#define ASCOLTO_H

#include "ascolto/audio_types.h"
#include "ascolto/audio_processing.h"
#include "ascolto/capture_buffer.h"
#include "ascolto/live_translation.h"
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include "ascolto/storage.h"
#include "ascolto/local_stt.h"
#include "ascolto/deferred.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ASCOLTO_WHISTLE_EMBED_DIM 512
#define ASCOLTO_VOICEPRINT_DIM 16
#define ASCOLTO_MAX_WORDS 128
#define ASCOLTO_MAX_SPEAKERS 16

/* --------------------------------------------------------------------------
 * Persistent Configuration (~/.config/ascolto/config.json)
 * -------------------------------------------------------------------------- */
typedef struct {
    bool auto_trigger_mic;          /* Automatically start/stop when mic is active */
    bool paused;                    /* Legacy monitoring pause preference (macOS pauses the session instead) */
    bool cloud_recap;              /* Opt-in cloud audio transcription and recap */
    bool recap_tts;                /* Optional cloud MP3 rendering */
    char control_socket[512];      /* Private local CLI socket */
    char recap_python[512];        /* Interpreter with scripts/requirements-recap.txt installed */
    bool save_audio;                /* Save compressed stereo .m4a (L=MIC, R=SYS) for reprocessing */
    bool live_translation;          /* Translate completed SYS turns into Italian during the call */
    bool live_correction;           /* Refine live captions a few seconds later with Whisper turbo */
    bool image_screenshots;         /* Add screenshots taken during a call to its transcript */
    bool image_clipboard;           /* Add images copied to the clipboard during a call */
    bool image_notifications;       /* Notify when an image is added to a call */
    char language[16];              /* "auto", "it", "en", "de", "fr", "es", "nl", "pl" */
    uint32_t mic_device_id;         /* 0 = system default input device */
    uint32_t sys_device_id;         /* macOS: always 0; SYS comes from the process tap */
    float diarizer_threshold;       /* Default 0.60 (0.72 high, 0.60 balanced, 0.48 conservative) */
    char output_dir[512];           /* Default ~/Documents/Ascolto */
    char config_path[512];          /* Default ~/.config/ascolto/config.json */
    char keywords_path[512];        /* Default ~/.config/ascolto/keywords.txt */
    char model_path[512];           /* Default models/whistle.cact */
} ascolto_config_t;

void ascolto_config_init_defaults(ascolto_config_t* cfg);
int ascolto_config_load(ascolto_config_t* cfg, const char* path_override);
int ascolto_config_save(const ascolto_config_t* cfg, const char* path_override);
/* Reads keywords file into a newline-separated buffer suitable for Whistle */
int ascolto_config_load_keywords(const ascolto_config_t* cfg, char* out_buf, size_t out_cap);
/* Appends comma-separated attendees as newline-separated keywords; leaves the
   keywords untouched when there are none */
void ascolto_keywords_append_attendees(char* keywords, size_t cap, const char* attendees);

/* --------------------------------------------------------------------------
 * Microphone Activity Monitor (CoreAudio + Simulated Backend)
 * -------------------------------------------------------------------------- */
typedef struct {
    uint32_t device_id;
    char device_name[128];
    double sample_rate;
    bool is_input;
    bool is_default_input;
    bool is_default_output;
    bool is_running_somewhere;
} ascolto_macos_device_info_t;

int ascolto_macos_list_devices(ascolto_macos_device_info_t* out_devices, int max_devices);
int ascolto_macos_default_mic_status(ascolto_macos_device_info_t* out_info);
int ascolto_macos_device_status(uint32_t device_id, ascolto_macos_device_info_t* out_info);

/* Diagnostic records contain timings and states only, and are written off-main. */
void ascolto_diagnostics_init(const char* config_path);
void ascolto_diagnostic(const char* format, ...) __attribute__((format(printf, 1, 2)));

/* Queries all external processes currently using Audio Input (MIC) and Audio Output (SYS).
   Formats human-readable lists into out_in_apps and out_out_apps.
   Returns true if at least one external app is using the microphone (input). */
bool ascolto_macos_query_audio_apps(
    char* out_in_apps,
    size_t in_cap,
    char* out_out_apps,
    size_t out_cap
);

typedef struct {
    bool ax_trusted;                /* Accessibility permission granted */
    bool calendar_authorized;       /* EventKit Calendar permission granted */
    char window_title[256];         /* Active call window title from AXUIElement */
    char calendar_title[256];       /* Active meeting title from macOS Calendar */
    char calendar_organizer[128];   /* Organizer name */
    char calendar_attendees[512];   /* Comma-separated participant names */
    char calendar_notes[512];       /* Short description / agenda from Calendar event */
} ascolto_call_metadata_t;

void ascolto_macos_query_call_metadata(
    const char* active_app_name,
    ascolto_call_metadata_t* out_meta
);
void ascolto_macos_request_accessibility_permission(void);
void ascolto_macos_request_calendar_permission(void);

/* Permission state is queried without prompting or changing TCC records. */
typedef enum {
    ASCOLTO_PERMISSION_NOT_DETERMINED = 0,
    ASCOLTO_PERMISSION_DENIED,
    ASCOLTO_PERMISSION_GRANTED,
    ASCOLTO_PERMISSION_RESTRICTED
} ascolto_permission_state_t;

ascolto_permission_state_t ascolto_macos_microphone_permission_state(void);
ascolto_permission_state_t ascolto_macos_audio_capture_permission_state(void);
/* Attempts a tap so macOS registers the app and can show the audio-only prompt. */
bool ascolto_macos_request_audio_capture_permission(void);
/* Audio has arrived from the system tap in this process. */
bool ascolto_macos_audio_capture_observed(void);
/* Report system audio as granted at launch when an earlier call heard it. */
void ascolto_macos_remember_audio_capture_permission(bool granted);
ascolto_permission_state_t ascolto_macos_calendar_permission_state(void);

/* Requests microphone consent on the main thread. The capture monitor observes
   the resulting authorization; denial does not start a capture stream. */
void ascolto_macos_request_microphone_permission(void);

/* --------------------------------------------------------------------------
 * Whistle (Cactus Compute Needle C Engine) Wrapper
 * -------------------------------------------------------------------------- */
typedef struct {
    char word[64];
    double start_s;
    double end_s;
    float probability;
} ascolto_word_t;

typedef struct {
    char text[2048];
    char language[16];
    float ttft_ms;
    float decode_tps;
    int num_words;
    ascolto_word_t words[ASCOLTO_MAX_WORDS];
    char raw_json[8192];
} ascolto_transcript_result_t;

typedef struct {
    unsigned char* model_bytes;
    size_t model_size;
    bool loaded;
} ascolto_whistle_t;

int ascolto_whistle_init(ascolto_whistle_t* w, const char* model_path);
void ascolto_whistle_free(ascolto_whistle_t* w);

int ascolto_whistle_transcribe(
    ascolto_whistle_t* w,
    const float* pcm,
    int num_samples,
    const char* language,
    const char* keywords,
    bool word_timestamps,
    ascolto_transcript_result_t* out_result
);

int ascolto_whistle_embed_frames(
    ascolto_whistle_t* w,
    const float* pcm,
    int num_samples,
    float** out_embeddings,
    int* out_frames
);

int ascolto_whistle_stream_push(
    ascolto_whistle_t* w,
    const float* pcm,
    int num_samples,
    const char* language,
    const char* keywords,
    char* out_json,
    int out_capacity
);

int ascolto_whistle_stream_finalize(
    ascolto_whistle_t* w,
    char* out_json,
    int out_capacity
);

/* --------------------------------------------------------------------------
 * Speaker Diarization (Me vs Others + Multi-Speaker Clustering on SYS)
 * -------------------------------------------------------------------------- */
typedef struct {
    int voiced_frames;
    float f0_mean_hz;
    float f0_std_hz;
    float spectral_centroid_hz;
    float spectral_rolloff_hz;
    float zcr;
    float band_energy[6];
    float whistle_proj[5];
    float feature_vec[ASCOLTO_VOICEPRINT_DIM];
} ascolto_voiceprint_t;

typedef struct {
    int speaker_id;
    char label[32];
    int segment_count;
    float centroid[ASCOLTO_VOICEPRINT_DIM];
    float mean_f0_hz;
    float mean_centroid_hz;
} ascolto_speaker_cluster_t;

typedef struct {
    float similarity_threshold;
    int num_speakers;
    ascolto_speaker_cluster_t speakers[ASCOLTO_MAX_SPEAKERS];
} ascolto_diarizer_t;

void ascolto_diarizer_init(ascolto_diarizer_t* d, float similarity_threshold);

void ascolto_extract_voiceprint(
    const float* pcm,
    int num_samples,
    const float* whistle_frames,
    int num_whistle_frames,
    ascolto_voiceprint_t* out_vp
);

float ascolto_voiceprint_similarity(
    const ascolto_voiceprint_t* a,
    const float* cluster_centroid
);

const char* ascolto_diarizer_identify(
    ascolto_diarizer_t* d,
    ascolto_channel_t channel,
    const ascolto_voiceprint_t* vp,
    float* out_best_similarity,
    bool* out_is_new_speaker
);

/* --------------------------------------------------------------------------
 * Online Streaming VAD & Live App Controller (Menu Bar + Background Worker)
 * -------------------------------------------------------------------------- */
typedef enum {
    ASCOLTO_STATE_IDLE = 0,      /* Waiting for microphone activation */
    ASCOLTO_STATE_RECORDING = 1, /* Actively capturing & transcribing call */
    ASCOLTO_STATE_PAUSED = 2,    /* Auto-trigger paused by user */
    ASCOLTO_STATE_STOPPING = 3   /* Stop committed; queued audio is still draining */
} ascolto_app_state_t;

const char* ascolto_app_state_label(ascolto_app_state_t st);

typedef struct ascolto_macos_capture_s ascolto_macos_capture_t;

/* UI-readable state. Its mutex is held only for copying, never for ASR or I/O. */
typedef struct {
    ascolto_config_t config;
    ascolto_app_state_t state;
    bool sys_audio_permission_ok;
    ascolto_permission_state_t microphone_permission;
    ascolto_permission_state_t audio_capture_permission;
    ascolto_permission_state_t accessibility_permission;
    ascolto_permission_state_t calendar_permission;
    bool mic_hardware_active;
    bool transcription_error;
    float last_mic_rms_db;
    float last_sys_rms_db;
    char active_mic_name[128];
    char active_in_apps[256];
    char active_out_apps[256];
    ascolto_call_metadata_t call_meta;
    char last_speaker[32];
    char last_utterance_text[256];
    char current_md_path[512];
    int storage_error;
    int settings_error;
    int utterances;
    int remote_speakers;
    double session_start_s;
    /* The open session discards incoming audio. It remains RECORDING so stop,
     * draining and the automatic call end keep working; it is not persisted. */
    bool session_paused;
    int64_t mic_samples;
    int64_t sys_samples;
    int64_t capture_dropped_samples;
    int64_t mic_padding;
    /* Samples the system channel never delivered: the live transcript reads
     * that channel, so an all-padding call has nothing to show. */
    int64_t sys_padding;
    /* Archive row of the call being recorded; 0 when no session owns the
     * capture. The call list uses it to protect that call from deletion. */
    int64_t database_session;
} ascolto_live_snapshot_t;

/* Resources owned by the transcript writer for one session. */
typedef struct {
    bool save_audio;
    bool meta_written;
    int64_t database_session;
    int64_t deferred_job;
    int64_t synced_samples[2];
    bool retain_audio;
    ascolto_storage_writer_t storage_writer;
    int storage_error;
    char md_path[512];
    char jsonl_path[512];
    char mic_raw_path[512];
    char sys_raw_path[512];
    char m4a_path[512];
    FILE *md;
    FILE *jsonl;
    FILE *mic_raw;
    FILE *sys_raw;
} ascolto_transcript_files_t;

/* Live Application Controller state shared between CoreAudio, Worker, and Menu Bar UI */
typedef struct ascolto_live_app_s {
    pthread_mutex_t lock;
    pthread_cond_t session_cond;
    pthread_mutex_t snapshot_lock;
    pthread_mutex_t asr_lock;
    /* The recognition engine is a single shared resource. A copied controller
       (the post-call replay context) points at the owner's lock instead of
       serializing against itself, so a replay and a live call never enter the
       engine together. */
    pthread_mutex_t *asr_mutex;
    pthread_mutex_t live_lock;
    ascolto_live_snapshot_t snapshot;
    struct ascolto_live_runtime *live_runtime;
    /* Owned alongside live_runtime: the runtime keeps only its interface. */
    struct ascolto_live_refiner_context *live_refiner;
    bool live_active;
    bool live_language_missing; /* macOS translation pack absent or pair unsupported */
    char live_status[128];
    /* Turns read by the live panel and the recording call's detail. Bounded and
       evicted whole; ids stay stable so a turn's text can be replaced in place. */
    ascolto_live_turns_t live_turns;
    ascolto_macos_capture_t* capture;
    /* The capture queue owns the sample positions, so it is the one place that can
       apply a pause boundary where the samples were captured. Producers that feed
       the controller directly leave this empty and keep the flag semantics. */
    void (*capture_pause_hook)(void* context, bool paused);
    void* capture_pause_context;
    uint64_t session_generation;
    ascolto_config_t config;
    int settings_error;
    ascolto_whistle_t* whistle;
    ascolto_local_models_t* local_models;
    ascolto_local_stt_t local_stt;
    ascolto_deferred_worker_t *deferred_worker;
    struct ascolto_deferred_replay_state *deferred_replay;
    bool transcription_error;
    ascolto_diarizer_t diarizer;
    ascolto_audio_chunker_t mic_chunks;
    ascolto_audio_chunker_t sys_chunks;

    ascolto_app_state_t state;
    bool session_paused;
    bool manual_override_active;
    bool manual_stop_for_current_call;
    bool mic_hardware_active;
    bool sys_audio_permission_ok;
    ascolto_permission_state_t microphone_permission;
    ascolto_permission_state_t audio_capture_permission;
    ascolto_permission_state_t accessibility_permission;
    ascolto_permission_state_t calendar_permission;
    float last_mic_rms_db;
    float last_sys_rms_db;

    float pending_audio[2][ASCOLTO_FRAME_SAMPLES];
    int pending_audio_count[2];
    int64_t capture_dropped_samples;
    int64_t capture_padded_samples[2];

    char active_mic_name[128];
    char active_in_apps[256];
    char active_out_apps[256];
    ascolto_call_metadata_t call_meta;

    double session_start_epoch_s;
    int session_utterance_count;
    ascolto_transcript_files_t files;
    char last_speaker[32];
    char last_utterance_text[256];

} ascolto_live_app_t;

int ascolto_live_app_init(ascolto_live_app_t* app, ascolto_whistle_t* whistle, const char* config_path);
void ascolto_live_app_free(ascolto_live_app_t* app);

/* Copies current monitor/session state into the UI snapshot. Call off the UI
   thread without holding app->lock. */
void ascolto_live_app_publish_snapshot(ascolto_live_app_t* app);

/* State & Menu Bar action handlers (thread-safe) */
int ascolto_live_app_start_session(ascolto_live_app_t* app, bool is_manual);
int ascolto_live_app_stop_session(ascolto_live_app_t* app);
void ascolto_live_app_on_mic_hardware_change(ascolto_live_app_t* app, bool mic_active, const char* mic_name);
void ascolto_live_app_set_paused(ascolto_live_app_t* app, bool paused);
void ascolto_live_app_set_auto_trigger(ascolto_live_app_t* app, bool enabled);
void ascolto_live_app_set_save_audio(ascolto_live_app_t* app, bool enabled);
void ascolto_live_app_set_live_translation(ascolto_live_app_t* app, bool enabled);
/* Saves the preference only: a running session keeps the choice it started with. */
void ascolto_live_app_set_live_correction(ascolto_live_app_t* app, bool enabled);
typedef enum { ASCOLTO_IMAGE_SCREENSHOTS, ASCOLTO_IMAGE_CLIPBOARD, ASCOLTO_IMAGE_NOTIFICATIONS } ascolto_image_option_t;
/* Saved at once; a running call keeps the choice it started with. */
void ascolto_live_app_set_image_option(ascolto_live_app_t* app, ascolto_image_option_t option, bool enabled);
void ascolto_live_app_copy_live_state(ascolto_live_app_t* app, ascolto_live_turns_t* turns, char* status, size_t status_cap, bool* active, bool* language_missing);
void ascolto_live_app_set_cloud_recap(ascolto_live_app_t* app, bool enabled);
void ascolto_live_app_set_recap_tts(ascolto_live_app_t* app, bool enabled);
int ascolto_recap_start(const ascolto_config_t* config, const char* md_path, bool mp3_only, bool prepare_only);
void ascolto_archive_wait(void);
/* Compresses the raw channels into the two mono files of the folder that holds
 * archive (any path in the call's Audio folder), then registers them. */
int ascolto_archive_finalize(const ascolto_config_t* config, const char* mic_raw, const char* sys_raw,
                            const char* archive, const char* md_path);
/* microphone.m4a and call.m4a inside a call's Audio folder. */
void ascolto_archive_channel_paths(const char* audio_folder, char* mic, char* sys, size_t size);

void ascolto_live_app_set_language(ascolto_live_app_t* app, const char* lang);
int ascolto_live_app_set_output_directory(ascolto_live_app_t* app, const char* path);
void ascolto_live_app_set_devices(ascolto_live_app_t* app, uint32_t mic_dev_id, uint32_t sys_dev_id);
void ascolto_live_app_set_diarizer_threshold(ascolto_live_app_t* app, float threshold);

/* Feed live 16kHz mono float audio chunks into the active session */
void ascolto_live_app_feed_audio(
    ascolto_live_app_t* app,
    ascolto_channel_t channel,
    const float* samples,
    int num_samples
);

/* Formats the current status bar title string (e.g. "🎙️ Ascolto" or "🔴 01:23" or "⏸️ Ascolto") */
void ascolto_live_app_format_statusbar(ascolto_live_app_t* app, char* out_buf, size_t out_cap);
void ascolto_live_app_read_snapshot(ascolto_live_app_t* app, ascolto_live_snapshot_t* snapshot);

/* Opaque live translation runtime; start/stop are serialized with the session. */
typedef struct ascolto_live_runtime ascolto_live_runtime_t;
ascolto_live_runtime_t* ascolto_live_runtime_start(ascolto_live_app_t* app);
/* Starts the runtime with an injected refinement model: after each pause the
   channel's recent audio is re-decoded and its turns replaced in place. A NULL
   refiner (what ascolto_live_runtime_start passes) produces today's captions. */
ascolto_live_runtime_t* ascolto_live_runtime_start_with_refiner(
    ascolto_live_app_t* app, const ascolto_live_refiner_t* refiner);
void ascolto_live_runtime_stop(ascolto_live_runtime_t* runtime);
/* Test seam: replaces the Apple translator without changing production wiring. */
typedef int (*ascolto_live_translate_test_cb_t)(void *ctx, const char *text,
    const char *source_language, char *translated, size_t translated_cap,
    char *error, size_t error_cap);
void ascolto_live_runtime_set_translator_for_testing(ascolto_live_runtime_t* runtime,
    ascolto_live_translate_test_cb_t translate, void* ctx);
/* Both channels are captioned: the microphone as "Io" and system audio as
   "Altri", each with its own pipeline. */
void ascolto_live_runtime_set_translation(struct ascolto_live_runtime* runtime, bool enabled);
void ascolto_live_runtime_feed(ascolto_live_runtime_t* runtime, ascolto_channel_t channel,
                               const float* samples, int count);
/* The keyword prompt this runtime passes to Whistle; empty when there is none. */
const char* ascolto_live_runtime_keywords(const ascolto_live_runtime_t* runtime);

/* --------------------------------------------------------------------------
 * Real-Time macOS Audio Capture Engine (AudioQueue / CoreAudio)
 * -------------------------------------------------------------------------- */

ascolto_macos_capture_t* ascolto_macos_capture_start(ascolto_live_app_t* app);
void ascolto_macos_capture_stop(ascolto_macos_capture_t* cap);
void ascolto_macos_capture_finish_session(ascolto_macos_capture_t* cap, uint64_t generation);

/* --------------------------------------------------------------------------
 * macOS Menu Bar UI Entrypoint (AppKit NSStatusBar)
 * -------------------------------------------------------------------------- */
int ascolto_run_menubar_app(ascolto_live_app_t* app, ascolto_macos_capture_t** capture);

#ifdef __cplusplus
}
#endif

#endif /* ASCOLTO_H */
