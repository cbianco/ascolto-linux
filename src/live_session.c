#include "ascolto.h"
#include "macos/transcript.h"
#include "macos/live_refiner.h"
#include "ascolto/storage.h"
#include "ascolto/filesystem.h"
#include "ascolto/deferred_store.h"
#include "ascolto/ai_settings.h"
#include "ascolto/echo.h"
#include <fcntl.h>
#include <CommonCrypto/CommonDigest.h>

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

const char* ascolto_app_state_label(ascolto_app_state_t st) {
    switch (st) {
        case ASCOLTO_STATE_RECORDING: return "RECORDING";
        case ASCOLTO_STATE_PAUSED:    return "PAUSED";
        case ASCOLTO_STATE_STOPPING:  return "STOPPING";
        default:                      return "IDLE";
    }
}

static double now_monotonic_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void format_mm_ss(double seconds, char* out, size_t cap) {
    if (seconds < 0.0) seconds = 0.0;
    int total = (int)seconds;
    int mm = total / 60;
    int ss = total % 60;
    snprintf(out, cap, "%02d:%02d", mm, ss);
}

static void publish_snapshot_unlocked(ascolto_live_app_t* app) {
    pthread_mutex_lock(&app->snapshot_lock);
    ascolto_live_snapshot_t* snapshot = &app->snapshot;
    snapshot->config = app->config;
    snapshot->state = app->state;
    snapshot->session_paused = app->session_paused;
    snapshot->sys_audio_permission_ok = app->sys_audio_permission_ok;
    snapshot->microphone_permission = app->microphone_permission;
    snapshot->audio_capture_permission = app->audio_capture_permission;
    snapshot->accessibility_permission = app->accessibility_permission;
    snapshot->calendar_permission = app->calendar_permission;
    snapshot->mic_hardware_active = app->mic_hardware_active;
    snapshot->transcription_error = app->transcription_error;
    snapshot->last_mic_rms_db = app->last_mic_rms_db;
    snapshot->last_sys_rms_db = app->last_sys_rms_db;
    memcpy(snapshot->active_mic_name, app->active_mic_name, sizeof(snapshot->active_mic_name));
    memcpy(snapshot->active_in_apps, app->active_in_apps, sizeof(snapshot->active_in_apps));
    memcpy(snapshot->active_out_apps, app->active_out_apps, sizeof(snapshot->active_out_apps));
    snapshot->call_meta = app->call_meta;
    memcpy(snapshot->last_speaker, app->last_speaker, sizeof(snapshot->last_speaker));
    memcpy(snapshot->last_utterance_text, app->last_utterance_text, sizeof(snapshot->last_utterance_text));
    memcpy(snapshot->current_md_path, app->files.md_path, sizeof(snapshot->current_md_path));
    snapshot->settings_error = app->settings_error;
    snapshot->storage_error = app->files.storage_error;
    snapshot->utterances = app->session_utterance_count;
    snapshot->remote_speakers = app->diarizer.num_speakers;
    snapshot->session_start_s = app->session_start_epoch_s;
    snapshot->mic_samples = app->mic_chunks.total_samples_processed;
    snapshot->sys_samples = app->sys_chunks.total_samples_processed;
    snapshot->capture_dropped_samples = app->capture_dropped_samples;
    snapshot->mic_padding = app->capture_padded_samples[ASCOLTO_CHANNEL_MIC];
    snapshot->sys_padding = app->capture_padded_samples[ASCOLTO_CHANNEL_SYS];
    snapshot->database_session = app->files.database_session;
    pthread_mutex_unlock(&app->snapshot_lock);
}

void ascolto_live_app_read_snapshot(ascolto_live_app_t* app, ascolto_live_snapshot_t* snapshot) {
    if (!app || !snapshot) return;
    pthread_mutex_lock(&app->snapshot_lock);
    *snapshot = app->snapshot;
    pthread_mutex_unlock(&app->snapshot_lock);
}

void ascolto_live_app_publish_snapshot(ascolto_live_app_t* app) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
}

/* Checkpoints contain no PCM. Their explicit version and source digest prevent
 * reuse after a pipeline/schema change or modification of a saved segment. */
typedef struct {
    unsigned char pcm_digest[32];
    ascolto_transcript_result_t transcript;
    ascolto_voiceprint_t voiceprint;
    bool voiceprint_ready;
} deferred_checkpoint_t;
struct ascolto_deferred_replay_state {
    ascolto_deferred_store_t *store;
    const ascolto_deferred_job_t *job;
    int64_t ordinal, position;
    bool (*should_stop)(void *);
    void *stop_context;
    bool interrupted;
    unsigned checkpoint_version;
    int mic_source;
};

/* One engine, one lock: a context that shares the engine shares its lock. */
static pthread_mutex_t *engine_lock(ascolto_live_app_t *app) {
    return app->asr_mutex ? app->asr_mutex : &app->asr_lock;
}

static int deferred_cached(ascolto_live_app_t *app, ascolto_channel_t channel,
                           const float *pcm, int count, double start, double end,
                           deferred_checkpoint_t *checkpoint) {
    struct ascolto_deferred_replay_state *r = app->deferred_replay;
    if (!r) return 0;
    if (r->checkpoint_version == 3 && channel == ASCOLTO_CHANNEL_MIC) {
        /* Bind the checkpoint to both original and processed MIC. Reading with
         * pread leaves replay's source cursor untouched; bounded blocks also
         * preserve the worker's small stack. Missing source tails are silence. */
        CC_SHA256_CTX digest;
        CC_SHA256_Init(&digest);
        int64_t offset = llround(start * ASCOLTO_SAMPLE_RATE);
        for (int position = 0; position < count; position += ASCOLTO_FRAME_SAMPLES) {
            float original[ASCOLTO_FRAME_SAMPLES] = {0};
            int n = count - position;
            if (n > ASCOLTO_FRAME_SAMPLES) n = ASCOLTO_FRAME_SAMPLES;
            size_t bytes = (size_t)n * sizeof(float), received = 0;
            while (received < bytes) {
                ssize_t read = pread(r->mic_source, (char *)original + received, bytes - received,
                    (off_t)((offset + position) * sizeof(float) + received));
                if (read < 0) { if (errno == EINTR) continue; return -1; }
                if (!read) break;
                received += (size_t)read;
            }
            CC_SHA256_Update(&digest, original, (CC_LONG)bytes);
        }
        CC_SHA256_Update(&digest, pcm, (CC_LONG)((size_t)count * sizeof(float)));
        CC_SHA256_Final(checkpoint->pcm_digest, &digest);
    } else CC_SHA256(pcm, (CC_LONG)((size_t)count * sizeof(float)), checkpoint->pcm_digest);
    ascolto_deferred_segment_t cached = {0};
    int rc = ascolto_deferred_segment_get(r->store, r->job->id, r->ordinal, &cached);
    if (rc == SQLITE_NOTFOUND) return 0;
    if (rc) return -1;
    bool matches = cached.checkpoint_version == r->checkpoint_version && cached.checkpoint_size == sizeof(*checkpoint) &&
        !strcmp(cached.channel, ascolto_channel_name(channel)) &&
        cached.start_ms == (int64_t)(start * 1000 + 0.5) && cached.end_ms == (int64_t)(end * 1000 + 0.5);
    if (matches) matches = !memcmp(checkpoint->pcm_digest, cached.checkpoint, sizeof(checkpoint->pcm_digest));
    if (matches) memcpy(checkpoint, cached.checkpoint, sizeof(*checkpoint));
    ascolto_deferred_segment_clear(&cached);
    return matches ? 1 : -1;
}

static void deferred_commit(ascolto_live_app_t *app, ascolto_channel_t channel,
                            double start, double end, float rms,
                            deferred_checkpoint_t *checkpoint, bool cached,
                            const char *speaker, float sim, bool is_new) {
    struct ascolto_deferred_replay_state *r = app->deferred_replay;
    if (!r || app->transcription_error) return;
    if (cached) { r->ordinal++; return; }
    ascolto_deferred_segment_t segment = {.ordinal = r->ordinal, .end_frame = r->position,
        .channel = (char *)ascolto_channel_name(channel), .checkpoint_version = r->checkpoint_version,
        .checkpoint = checkpoint, .checkpoint_size = sizeof(*checkpoint),
        .start_ms = (int64_t)(start * 1000 + 0.5), .end_ms = (int64_t)(end * 1000 + 0.5)};
    char metadata[512];
    snprintf(metadata, sizeof(metadata),
        "{\"is_new_speaker\":%s,\"similarity\":%.3f,\"f0_hz\":%.1f,\"rms_db\":%.1f,\"ttft_ms\":null,\"local_model\":\"%s\",\"post_call\":true,\"echo_cancellation\":%s}",
        is_new ? "true" : "false", sim, checkpoint->voiceprint.f0_mean_hz, rms, app->local_stt.id,
        channel == ASCOLTO_CHANNEL_MIC && r->checkpoint_version == 3 ? "\"speexdsp-1.2.1\"" : "null");
    ascolto_db_utterance_t turn = {.session_id = r->job->session_id,
        .start_ms = segment.start_ms, .end_ms = segment.end_ms, .channel = segment.channel,
        .speaker_label = speaker, .text = checkpoint->transcript.text,
        .language = checkpoint->transcript.language,
        .source_app = channel == ASCOLTO_CHANNEL_MIC ? app->active_in_apps : app->active_out_apps,
        .metadata_json = metadata};
    int rc = ascolto_deferred_segment_commit(r->store, r->job->id, &segment, speaker ? &turn : NULL);
    if (rc) { app->transcription_error = true; app->files.storage_error = rc; }
    else {
        r->ordinal++;
        if (speaker && ascolto_storage_publish(ascolto_deferred_store_database(r->store), r->job->session_id)) {
            app->transcription_error = true;
            app->files.storage_error = SQLITE_IOERR;
        }
    }
}

static void on_audio_chunk(ascolto_channel_t channel, const float *pcm,
    int num_samples, double start_s, double end_s, float rms_db, void *userdata) {
    ascolto_live_app_t *app = userdata;
    if (!app || !app->whistle || !app->whistle->loaded || app->transcription_error) return;
    struct ascolto_deferred_replay_state *r = app->deferred_replay;
    if (r && (r->interrupted || r->should_stop(r->stop_context))) { r->interrupted = true; return; }
    char kw_buf[4096];
    if (!r) {
        ascolto_config_load_keywords(&app->config, kw_buf, sizeof(kw_buf));
        ascolto_keywords_append_attendees(kw_buf, sizeof(kw_buf), app->call_meta.calendar_attendees);
    }
    const char *keywords = r ? r->job->keywords : kw_buf;
    deferred_checkpoint_t checkpoint = {0};
    int cached = deferred_cached(app, channel, pcm, num_samples, start_s, end_s, &checkpoint);
    if (cached < 0) { app->transcription_error = true; return; }
    ascolto_transcript_result_t *tr = &checkpoint.transcript;
    if (!cached) {
        int tok;
        pthread_mutex_lock(engine_lock(app));
        if (app->local_stt.context) {
            ascolto_stt_text_t result = {0};
            tok = ascolto_local_stt_transcribe(app->local_models, &app->local_stt, pcm, num_samples,
                app->config.language, keywords && keywords[0] ? keywords : NULL, &result);
            if (!tok) {
                snprintf(tr->text, sizeof(tr->text), "%s", result.text);
                snprintf(tr->language, sizeof(tr->language), "%s", result.language);
            }
        } else {
            tok = ascolto_whistle_transcribe(app->whistle, pcm, num_samples, app->config.language,
                keywords && keywords[0] ? keywords : NULL, true, tr);
        }
        pthread_mutex_unlock(engine_lock(app));
        if (tok < 0 || (app->local_stt.context && tok != 0)) { app->transcription_error = true; return; }
    }
    if (!tr->text[0]) {
        deferred_commit(app, channel, start_s, end_s, rms_db, &checkpoint, cached, NULL, 0, false);
        return;
    }
    if (!checkpoint.voiceprint_ready) {
        float *emb = NULL;
        int n_frames = 0;
        pthread_mutex_lock(engine_lock(app));
        ascolto_whistle_embed_frames(app->whistle, pcm, num_samples, &emb, &n_frames);
        pthread_mutex_unlock(engine_lock(app));
        ascolto_extract_voiceprint(pcm, num_samples, emb, n_frames, &checkpoint.voiceprint);
        free(emb);
        checkpoint.voiceprint_ready = true;
    }
    float sim = 1;
    bool is_new = false;
    const char *speaker = ascolto_diarizer_identify(&app->diarizer, channel, &checkpoint.voiceprint, &sim, &is_new);
    app->session_utterance_count++;
    snprintf(app->last_speaker, sizeof(app->last_speaker), "%s", speaker);
    snprintf(app->last_utterance_text, sizeof(app->last_utterance_text), "%s", tr->text);
    if (r) deferred_commit(app, channel, start_s, end_s, rms_db, &checkpoint, cached, speaker, sim, is_new);
    else ascolto_transcript_write_turn(app, channel, start_s, end_s, rms_db, &checkpoint.voiceprint, tr, speaker, sim, is_new);
}

int ascolto_live_app_init(ascolto_live_app_t* app, ascolto_whistle_t* whistle, const char* config_path) {
    if (!app) return -1;
    memset(app, 0, sizeof(*app));
    pthread_mutex_init(&app->lock, NULL);
    pthread_cond_init(&app->session_cond, NULL);
    pthread_mutex_init(&app->snapshot_lock, NULL);
    pthread_mutex_init(&app->asr_lock, NULL);
    app->asr_mutex = &app->asr_lock;
    pthread_mutex_init(&app->live_lock, NULL);

    ascolto_config_init_defaults(&app->config);
    if (ascolto_config_load(&app->config, config_path) == -1 || ascolto_config_save(&app->config, config_path)) return -1;

    app->whistle = whistle;
    app->local_models = ascolto_local_models_create(app->config.config_path);
    if (!app->local_models) return -1;
    ascolto_diarizer_init(&app->diarizer, app->config.diarizer_threshold);

    if (ascolto_audio_chunker_init(&app->mic_chunks, ASCOLTO_CHANNEL_MIC) ||
        ascolto_audio_chunker_init(&app->sys_chunks, ASCOLTO_CHANNEL_SYS)) return -1;

    app->state = ASCOLTO_STATE_IDLE;
    app->sys_audio_permission_ok = false;
    app->last_mic_rms_db = -100.0f;
    app->last_sys_rms_db = -100.0f;
    memset(app->pending_audio_count, 0, sizeof(app->pending_audio_count));
    app->capture_dropped_samples = 0;
    memset(app->capture_padded_samples, 0, sizeof(app->capture_padded_samples));
    snprintf(app->active_mic_name, sizeof(app->active_mic_name), "Predefinito di sistema");
    snprintf(app->active_in_apps, sizeof(app->active_in_apps), "Nessuna");
    snprintf(app->active_out_apps, sizeof(app->active_out_apps), "Nessuna");
    snprintf(app->last_utterance_text, sizeof(app->last_utterance_text), "Nessuna trascrizione recente");

    ascolto_macos_device_info_t def_mic;
    if (ascolto_macos_default_mic_status(&def_mic) == 0) {
        snprintf(app->active_mic_name, sizeof(app->active_mic_name), "%s", def_mic.device_name);
    }
    app->mic_hardware_active = ascolto_macos_query_audio_apps(
        app->active_in_apps, sizeof(app->active_in_apps),
        app->active_out_apps, sizeof(app->active_out_apps)
    );

    /* Startup runs before the UI. Only archive paths are restored, never live counters. */
    if (ascolto_storage_latest_transcript(app->config.config_path, app->files.md_path, sizeof(app->files.md_path), app->files.jsonl_path, sizeof(app->files.jsonl_path))) return -1;
    publish_snapshot_unlocked(app);
    return 0;
}

static void set_paused_unlocked(ascolto_live_app_t* app, bool paused);

/* Live correction is on when its model is installed and verified. Starting is
 * lazy: the runtime loads it on the refinement thread, not on session start. */
static bool live_refiner_ready(ascolto_live_app_t* app) {
    if (!app || !app->local_models) return false;
    ascolto_local_models_snapshot_t models = {0};
    ascolto_local_models_snapshot(app->local_models, &models);
    for (int index = 0; index < ASCOLTO_LOCAL_MODEL_COUNT; ++index)
        if (!strcmp(models.models[index].id, ASCOLTO_LIVE_REFINER_MODEL) &&
            models.models[index].state == ASCOLTO_MODEL_READY)
            return true;
    return false;
}

static void start_live_runtime_unlocked(ascolto_live_app_t* app) {
    if (!app || app->live_runtime) return;
    /* The choice is read here, at runtime start: a running session keeps it. */
    ascolto_live_refiner_context_t *refiner =
        app->config.live_correction && live_refiner_ready(app)
            ? ascolto_live_refiner_create(app->local_models) : NULL;
    const ascolto_live_refiner_t *interface = ascolto_live_refiner_interface(refiner);
    app->live_runtime = interface
        ? ascolto_live_runtime_start_with_refiner(app, interface)
        : ascolto_live_runtime_start(app);
    if (app->live_runtime && interface) app->live_refiner = refiner;
    else ascolto_live_refiner_destroy(refiner);
}

/* The runtime stop joins its refinement thread, so the private model session
 * is closed only after it returns. */
static void stop_live_runtime_unlocked(ascolto_live_app_t* app) {
    if (!app) return;
    if (app->live_runtime) {
        ascolto_live_runtime_stop(app->live_runtime);
        app->live_runtime = NULL;
    }
    ascolto_live_refiner_destroy(app->live_refiner);
    app->live_refiner = NULL;
}

static int start_session_unlocked(ascolto_live_app_t* app, bool is_manual) {
    /* A manual start while the open session is paused resumes that call. */
    if (app->state == ASCOLTO_STATE_RECORDING) {
        set_paused_unlocked(app, false);
        return 0;
    }
    if (app->state == ASCOLTO_STATE_STOPPING) return -2;

    /* Publish detected input before a potentially long model load. UI/status
       readers use this snapshot and the model manager's short-held mutex. */
    publish_snapshot_unlocked(app);
    double preparation_started = now_monotonic_s();
    if (app->deferred_worker) {
        ascolto_local_models_snapshot_t models = {0};
        ascolto_local_models_snapshot(app->local_models, &models);
        memset(&app->local_stt, 0, sizeof(app->local_stt));
        snprintf(app->local_stt.id, sizeof(app->local_stt.id), "%s", models.selected);
    } else if (ascolto_local_stt_begin(app->local_models, &app->local_stt)) return -1;
    ascolto_diagnostic("Session model ready manual=%d duration_ms=%.0f", is_manual,
                      (now_monotonic_s() - preparation_started) * 1000.0);
    app->transcription_error = false;
    if (ascolto_transcript_open(app, is_manual)) {
        if (!app->deferred_worker) ascolto_local_stt_end(app->local_models, &app->local_stt);
        return -1;
    }

    /* A new call starts with an empty panel: earlier turns belong to the call
       that produced them, and only that one. */
    pthread_mutex_lock(&app->live_lock);
    ascolto_live_turns_reset(&app->live_turns);
    pthread_mutex_unlock(&app->live_lock);
    /* The live transcript starts with the call; translation stays off until the
       user asks for it, so the panel shows text without sending it anywhere. */
    start_live_runtime_unlocked(app);
    ascolto_diarizer_init(&app->diarizer, app->config.diarizer_threshold);
    ascolto_audio_chunker_reset(&app->mic_chunks);
    ascolto_audio_chunker_reset(&app->sys_chunks);

    memset(app->pending_audio_count, 0, sizeof(app->pending_audio_count));
    app->last_sys_rms_db = -100.0f;
    app->capture_dropped_samples = 0;
    memset(app->capture_padded_samples, 0, sizeof(app->capture_padded_samples));

    app->session_paused = false;
    app->session_generation++;
    app->session_start_epoch_s = now_monotonic_s();    app->session_utterance_count = 0;
    app->manual_override_active = is_manual;
    app->state = ASCOLTO_STATE_RECORDING;
    return 0;
}

static void process_audio_unlocked(ascolto_live_app_t* app, ascolto_channel_t channel,
                                   const float* samples, int num_samples);

static int stop_session_unlocked(ascolto_live_app_t* app) {
    if (app->state != ASCOLTO_STATE_RECORDING && app->state != ASCOLTO_STATE_STOPPING) return 0;

    for (int ch = ASCOLTO_CHANNEL_SYS; ch >= ASCOLTO_CHANNEL_MIC; ch--) {
        if (app->pending_audio_count[ch] > 0) {
            /* The live runtime already received these samples when they arrived;
               feeding the partial frame again would duplicate the tail. */
            process_audio_unlocked(app, (ascolto_channel_t)ch, app->pending_audio[ch], app->pending_audio_count[ch]);
            app->pending_audio_count[ch] = 0;
        }
    }
    if (!app->deferred_worker) {
        ascolto_audio_chunker_flush(&app->sys_chunks, on_audio_chunk, app);
        ascolto_audio_chunker_flush(&app->mic_chunks, on_audio_chunk, app);
    }

    stop_live_runtime_unlocked(app);
    double elapsed = (double)(app->mic_chunks.total_samples_processed > app->sys_chunks.total_samples_processed ? app->mic_chunks.total_samples_processed : app->sys_chunks.total_samples_processed) / ASCOLTO_SAMPLE_RATE;

    ascolto_transcript_close(app, elapsed);
    if (!app->deferred_worker) ascolto_local_stt_end(app->local_models, &app->local_stt);

    app->manual_override_active = false;
    app->session_paused = false;
    app->state = ASCOLTO_STATE_IDLE;
    return 0;
}

int ascolto_live_app_start_session(ascolto_live_app_t* app, bool is_manual) {
    if (!app) return -1;
    ascolto_diagnostic("Session start requested manual=%d; waiting for processing lock", is_manual);
    pthread_mutex_lock(&app->lock);
    if (app->state == ASCOLTO_STATE_STOPPING) {
        pthread_mutex_unlock(&app->lock);
        return -2;
    }
    if (is_manual) {
        app->manual_stop_for_current_call = false;
    }
    int rc = start_session_unlocked(app, is_manual);
    ascolto_diagnostic("Session start completed result=%d generation=%llu state=%d", rc,
                      (unsigned long long)app->session_generation, app->state);
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
    return rc;
}

/* Enters and returns with app->lock held. A committed stop must finish even if
   preferences change during capture drain. Only its owner drains the generation. */
static int stop_session_locked(ascolto_live_app_t* app) {
    if (app->state == ASCOLTO_STATE_STOPPING) {
        while (app->state == ASCOLTO_STATE_STOPPING) {
            pthread_cond_wait(&app->session_cond, &app->lock);
        }
        return 0;
    }
    if (app->state != ASCOLTO_STATE_RECORDING) return 0;
    uint64_t generation = app->session_generation;
    ascolto_macos_capture_t* capture = app->capture;
    app->state = ASCOLTO_STATE_STOPPING;
    ascolto_storage_state(app->config.config_path, app->files.database_session, "stopping", NULL);
    ascolto_diagnostic("Session stop committed generation=%llu", (unsigned long long)generation);
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
    ascolto_macos_capture_finish_session(capture, generation);
    pthread_mutex_lock(&app->lock);
    int rc = 0;
    if (app->session_generation == generation && app->state == ASCOLTO_STATE_STOPPING) {
        rc = stop_session_unlocked(app);
    }
    publish_snapshot_unlocked(app);
    pthread_cond_broadcast(&app->session_cond);
    ascolto_diagnostic("Session stop completed generation=%llu state=%d", (unsigned long long)generation, app->state);
    return rc;
}

int ascolto_live_app_stop_session(ascolto_live_app_t* app) {
    if (!app) return -1;
    ascolto_diagnostic("Session stop requested; waiting for processing lock");
    pthread_mutex_lock(&app->lock);
    if (app->mic_hardware_active) app->manual_stop_for_current_call = true;
    int rc = stop_session_locked(app);
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
    return rc;
}

void ascolto_live_app_on_mic_hardware_change(ascolto_live_app_t* app, bool mic_active, const char* mic_name) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    if (!mic_active) app->manual_stop_for_current_call = false;
    app->mic_hardware_active = mic_active;
    if (mic_name && mic_name[0]) snprintf(app->active_mic_name, sizeof(app->active_mic_name), "%s", mic_name);
    if (app->config.auto_trigger_mic) {
        if (mic_active && app->state == ASCOLTO_STATE_IDLE && !app->manual_stop_for_current_call) {
            start_session_unlocked(app, false);
        } else if (!mic_active && app->state == ASCOLTO_STATE_RECORDING && !app->manual_override_active) {
            /* The automatic end closes a paused automatic session too. */
            stop_session_locked(app);
        }
    }
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
}

/* Called with app->lock held after a preference mutation. */
static bool save_preferences_unlocked(ascolto_live_app_t *app, const ascolto_config_t *previous) {
    app->settings_error = ascolto_config_save(&app->config, NULL);
    if (app->settings_error) app->config = *previous;
    publish_snapshot_unlocked(app);
    return !app->settings_error;
}

/* Pause belongs to the open session and is never persisted. The transition is
 * published to the capture queue, which owns the sample positions: it replaces
 * exactly the paused interval with equal-duration silence on both channels, even
 * when those samples only drain after a resume or a stop. Producers that feed
 * the controller directly have no queue and no hook, so feed_audio applies the
 * flag to the block it is given. */
static void set_paused_unlocked(ascolto_live_app_t* app, bool paused) {
    bool changed = app->session_paused != paused;
    app->session_paused = paused;
    if (changed && app->capture_pause_hook)
        app->capture_pause_hook(app->capture_pause_context, paused);
}

void ascolto_live_app_set_paused(ascolto_live_app_t* app, bool paused) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    if (app->state == ASCOLTO_STATE_RECORDING) set_paused_unlocked(app, paused);
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_auto_trigger(ascolto_live_app_t* app, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.auto_trigger_mic = enabled;
    if (!save_preferences_unlocked(app, &previous)) { pthread_mutex_unlock(&app->lock); return; }
    if (enabled && app->mic_hardware_active && app->state == ASCOLTO_STATE_IDLE) {
        start_session_unlocked(app, false);
    }
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_language(ascolto_live_app_t* app, const char* lang) {
    if (!app || !lang) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    snprintf(app->config.language, sizeof(app->config.language), "%s", lang);
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

int ascolto_live_app_set_output_directory(ascolto_live_app_t* app, const char* path) {
    if (!app || !path || path[0] != '/' || strlen(path) >= sizeof(app->config.output_dir) || ascolto_mkdir_p(path)) return -1;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    snprintf(app->config.output_dir, sizeof(app->config.output_dir), "%s", path);
    bool saved = save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
    return saved ? 0 : -1;
}

void ascolto_live_app_set_devices(ascolto_live_app_t* app, uint32_t mic_dev_id, uint32_t sys_dev_id) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.mic_device_id = mic_dev_id;
    app->config.sys_device_id = sys_dev_id;
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_diarizer_threshold(ascolto_live_app_t* app, float threshold) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.diarizer_threshold = threshold;
    save_preferences_unlocked(app, &previous);
    app->diarizer.similarity_threshold = app->config.diarizer_threshold;
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_live_translation(ascolto_live_app_t* app, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.live_translation = enabled;
    if (!save_preferences_unlocked(app, &previous)) {
        pthread_mutex_unlock(&app->lock);
        return;
    }
    if (app->live_runtime) {
        /* The runtime already owns the captions: only translation changes. */
        ascolto_live_runtime_set_translation(app->live_runtime, enabled);
    } else if (enabled && app->state == ASCOLTO_STATE_RECORDING) {
        start_live_runtime_unlocked(app);
    }
    /* The transcript runtime stays attached while the call is open: turning
       translation off only stops the translation, never the captions. */
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_live_correction(ascolto_live_app_t* app, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.live_correction = enabled;
    /* No live runtime change here: the next session reads the saved value. */
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_image_option(ascolto_live_app_t* app, ascolto_image_option_t option, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    if (option == ASCOLTO_IMAGE_SCREENSHOTS) app->config.image_screenshots = enabled;
    else if (option == ASCOLTO_IMAGE_CLIPBOARD) app->config.image_clipboard = enabled;
    else app->config.image_notifications = enabled;
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_copy_live_state(ascolto_live_app_t* app, ascolto_live_turns_t* turns,
                                      char* status, size_t status_cap, bool* active,
                                      bool* language_missing) {
    if (!app) return;
    pthread_mutex_lock(&app->live_lock);
    /* A plain struct copy: callers build strings and views after the unlock and
       never hold this mutex while doing UI work. */
    if (turns) *turns = app->live_turns;
    if (status && status_cap) snprintf(status, status_cap, "%s", app->live_status);
    if (active) *active = app->live_active;
    if (language_missing) *language_missing = app->live_language_missing;
    pthread_mutex_unlock(&app->live_lock);
}

void ascolto_live_app_set_save_audio(ascolto_live_app_t* app, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.save_audio = enabled;
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_cloud_recap(ascolto_live_app_t* app, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.cloud_recap = enabled;
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_set_recap_tts(ascolto_live_app_t* app, bool enabled) {
    if (!app) return;
    pthread_mutex_lock(&app->lock);
    ascolto_config_t previous = app->config;
    app->config.recap_tts = enabled;
    save_preferences_unlocked(app, &previous);
    pthread_mutex_unlock(&app->lock);
}

static void process_audio_unlocked(
    ascolto_live_app_t* app,
    ascolto_channel_t channel,
    const float* samples,
    int num_samples
) {
    if (!app || !samples || num_samples <= 0) return;
    if (app->state == ASCOLTO_STATE_RECORDING || app->state == ASCOLTO_STATE_STOPPING) {
        if (app->deferred_worker) {
            /* The capture consumer does bounded disk work only. No ASR/VAD callbacks. */
            FILE *raw = channel == ASCOLTO_CHANNEL_MIC ? app->files.mic_raw : app->files.sys_raw;
            ascolto_audio_chunker_t *timeline = channel == ASCOLTO_CHANNEL_MIC ? &app->mic_chunks : &app->sys_chunks;
            if (!raw || fwrite(samples, sizeof(float), (size_t)num_samples, raw) != (size_t)num_samples)
                app->files.storage_error = SQLITE_IOERR_WRITE;
            timeline->total_samples_processed += num_samples;
            if (raw && timeline->total_samples_processed - app->files.synced_samples[channel] >= ASCOLTO_SAMPLE_RATE) {
                if (fflush(raw) || fsync(fileno(raw))) app->files.storage_error = SQLITE_IOERR_FSYNC;
                app->files.synced_samples[channel] = timeline->total_samples_processed;
            }
            if (channel == ASCOLTO_CHANNEL_MIC) app->last_mic_rms_db = ascolto_audio_rms_db(samples, num_samples);
            else app->last_sys_rms_db = ascolto_audio_rms_db(samples, num_samples);
            return;
        }
        float chunk_db = ascolto_audio_rms_db(samples, num_samples);

        if (channel == ASCOLTO_CHANNEL_SYS) {
            if (app->files.sys_raw) fwrite(samples, sizeof(float), (size_t)num_samples, app->files.sys_raw);
            app->last_sys_rms_db = chunk_db;
            ascolto_audio_chunker_feed(&app->sys_chunks, samples, num_samples, on_audio_chunk, app);
        } else {
            if (app->files.mic_raw) fwrite(samples, sizeof(float), (size_t)num_samples, app->files.mic_raw);
            app->last_mic_rms_db = chunk_db;
            ascolto_audio_chunker_feed(&app->mic_chunks, samples, num_samples, on_audio_chunk, app);
        }
    }
}

void ascolto_live_app_feed_audio(ascolto_live_app_t* app, ascolto_channel_t channel,
                                 const float* samples, int num_samples) {
    if (!app || !samples || num_samples <= 0 || channel < 0 || channel > ASCOLTO_CHANNEL_SYS) return;
    pthread_mutex_lock(&app->lock);
    if (app->state == ASCOLTO_STATE_RECORDING || app->state == ASCOLTO_STATE_STOPPING) {
        /* Capture only enqueues PCM. The capture queue owns the pause timeline and
         * already delivers the paused interval as silence, so only a producer that
         * feeds this controller directly needs the flag applied here. Reading it
         * once per block keeps both channels of a pair on the same decision. */
        bool silenced = app->session_paused && !app->capture_pause_hook;
        /* Both channels reach the live panel: the microphone is the user and
           system audio is everybody else. */
        if (app->live_runtime) {
            if (!silenced) {
                ascolto_live_runtime_feed(app->live_runtime, channel, samples, num_samples);
            } else {
                float zeros[ASCOLTO_FRAME_SAMPLES] = {0};
                for (int remaining = num_samples; remaining > 0; ) {
                    int n = remaining > ASCOLTO_FRAME_SAMPLES ? ASCOLTO_FRAME_SAMPLES : remaining;
                    ascolto_live_runtime_feed(app->live_runtime, channel, zeros, n);
                    remaining -= n;
                }
            }
        }
        int ch = (int)channel;
        while (num_samples > 0) {
            int n = 320 - app->pending_audio_count[ch];
            if (n > num_samples) n = num_samples;
            if (silenced) memset(app->pending_audio[ch] + app->pending_audio_count[ch], 0, (size_t)n * sizeof(float));
            else memcpy(app->pending_audio[ch] + app->pending_audio_count[ch], samples, (size_t)n * sizeof(float));
            app->pending_audio_count[ch] += n;
            samples += n;
            num_samples -= n;
            if (app->pending_audio_count[ch] == 320) {
                process_audio_unlocked(app, channel, app->pending_audio[ch], 320);
                app->pending_audio_count[ch] = 0;
            }
        }
    }
    publish_snapshot_unlocked(app);
    pthread_mutex_unlock(&app->lock);
}

void ascolto_live_app_format_statusbar(ascolto_live_app_t* app, char* out_buf, size_t out_cap) {
    if (!app || !out_buf || out_cap == 0) return;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(app, &snapshot);
    if (snapshot.state == ASCOLTO_STATE_STOPPING) {
        snprintf(out_buf, out_cap, "Ascolto…");
    } else if (snapshot.session_paused) {
        char tbuf[16];
        format_mm_ss(now_monotonic_s() - snapshot.session_start_s, tbuf, sizeof(tbuf));
        snprintf(out_buf, out_cap, "⏸️ %s", tbuf);
    } else if (snapshot.state == ASCOLTO_STATE_RECORDING) {
        char tbuf[16];
        format_mm_ss(now_monotonic_s() - snapshot.session_start_s, tbuf, sizeof(tbuf));
        snprintf(out_buf, out_cap, "🔴 %s", tbuf);
    } else if (snapshot.state == ASCOLTO_STATE_PAUSED) {
        snprintf(out_buf, out_cap, "⏸️ Ascolto");
    } else {
        snprintf(out_buf, out_cap, "🎙️ Ascolto");
    }
}

void ascolto_live_app_free(ascolto_live_app_t* app) {
    if (!app) return;
    ascolto_live_app_stop_session(app);
    ascolto_deferred_stop(app->deferred_worker);
    app->deferred_worker = NULL;
    ascolto_archive_wait();
    pthread_mutex_lock(&app->lock);
    ascolto_audio_chunker_free(&app->mic_chunks);
    ascolto_audio_chunker_free(&app->sys_chunks);
    pthread_mutex_unlock(&app->lock);
    stop_live_runtime_unlocked(app);
    pthread_mutex_destroy(&app->asr_lock);
    pthread_mutex_destroy(&app->live_lock);
    pthread_mutex_destroy(&app->lock);
    pthread_cond_destroy(&app->session_cond);
    pthread_mutex_destroy(&app->snapshot_lock);
    ascolto_local_models_destroy(app->local_models);
}

static int deferred_job_metadata(ascolto_live_app_t *app, ascolto_deferred_store_t *store,
                                 const ascolto_deferred_job_t *job) {
    sqlite3 *db = ascolto_db_sqlite(ascolto_deferred_store_database(store));
    sqlite3_stmt *q = NULL;
    const char *query = "SELECT json_extract(?1,'$.in_app'),json_extract(?1,'$.out_app'),"
        "json_extract(?1,'$.mic'),json_extract(?1,'$.transcript_md'),json_extract(?1,'$.audio_m4a'),"
        "json_extract(?1,'$.retain_audio'),json_extract(?1,'$.cloud_recap'),json_extract(?1,'$.recap_tts'),"
        "json_extract(?1,'$.recap_python')";
    if (sqlite3_prepare_v2(db, query, -1, &q, NULL) != SQLITE_OK) return -1;
    sqlite3_bind_text(q, 1, job->metadata_json ? job->metadata_json : "{}", -1, SQLITE_STATIC);
    int rc = sqlite3_step(q);
    if (rc == SQLITE_ROW) {
        char *dest[] = {app->active_in_apps, app->active_out_apps, app->active_mic_name,
            app->files.md_path, app->files.m4a_path};
        size_t cap[] = {sizeof(app->active_in_apps), sizeof(app->active_out_apps), sizeof(app->active_mic_name),
            sizeof(app->files.md_path), sizeof(app->files.m4a_path)};
        for (int i = 0; i < 5; i++) {
            const char *value = (const char *)sqlite3_column_text(q, i);
            if (value && strlen(value) >= cap[i]) { rc = SQLITE_TOOBIG; break; }
            snprintf(dest[i], cap[i], "%s", value ? value : "");
        }
        app->files.retain_audio = sqlite3_column_int(q, 5) != 0;
        /* The legacy cloud recap and TTS switches are retired. A job queued
         * before the upgrade still carries them, and finishing it must not
         * upload audio or speak through a flow that no longer has a UI. */
        app->config.cloud_recap = false;
        app->config.recap_tts = false;
        const char *python = (const char *)sqlite3_column_text(q, 8);
        if (python && strlen(python) < sizeof(app->config.recap_python))
            snprintf(app->config.recap_python, sizeof(app->config.recap_python), "%s", python);
    }
    sqlite3_finalize(q);
    return rc == SQLITE_ROW ? 0 : -1;
}

int ascolto_deferred_process_job(ascolto_live_app_t *app, ascolto_deferred_store_t *store,
    const ascolto_deferred_job_t *job, bool (*should_stop)(void *), void *stop_context) {
    if (!app || !store || !job || !should_stop || job->sample_count < 0 ||
        !app->whistle || !app->whistle->loaded) return -1;
    FILE *source[2] = {NULL, NULL};
    const char *paths[2] = {job->mic_path, job->sys_path};
    struct stat original[2];
    int result = -1;
    ascolto_echo_t *echo = NULL;
    unsigned checkpoint_version = 3;
    for (int ch = 0; ch < 2; ch++) {
        int fd = open(paths[ch], O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (fd < 0) goto done;
        if (fstat(fd, &original[ch]) || !S_ISREG(original[ch].st_mode) ||
            original[ch].st_size % sizeof(float) != 0 ||
            original[ch].st_size / (int64_t)sizeof(float) > job->sample_count) { close(fd); goto done; }
        source[ch] = fdopen(fd, "rb");
        if (!source[ch]) { close(fd); goto done; }
    }
    /* In-flight complete-audio jobs retain their original pipeline on upgrade.
     * New calls and explicit re-transcriptions use version 3 with native AEC. */
    if (job->completed_segments) {
        ascolto_deferred_segment_t first = {0};
        int rc = ascolto_deferred_segment_get(store, job->id, 0, &first);
        if (!rc) checkpoint_version = first.checkpoint_version;
        ascolto_deferred_segment_clear(&first);
        if (rc || (checkpoint_version != 2 && checkpoint_version != 3)) goto done;
    }
    if (checkpoint_version == 3 && !(echo = ascolto_echo_create())) goto done;
    memset(&app->files, 0, sizeof(app->files));
    app->files.database_session = job->session_id;
    if (deferred_job_metadata(app, store, job)) goto done;
    snprintf(app->config.language, sizeof(app->config.language), "%s", job->language);
    app->config.diarizer_threshold = (float)job->diarizer_threshold;
    app->transcription_error = false;
    app->session_utterance_count = 0;
    app->last_sys_rms_db = app->last_mic_rms_db = -100;
    ascolto_diarizer_init(&app->diarizer, app->config.diarizer_threshold);
    if ((!app->mic_chunks.buffer && ascolto_audio_chunker_init(&app->mic_chunks, ASCOLTO_CHANNEL_MIC)) ||
        (!app->sys_chunks.buffer && ascolto_audio_chunker_init(&app->sys_chunks, ASCOLTO_CHANNEL_SYS))) goto done;
    ascolto_audio_chunker_reset(&app->mic_chunks);
    ascolto_audio_chunker_reset(&app->sys_chunks);
    struct ascolto_deferred_replay_state replay = {.store = store, .job = job,
        .should_stop = should_stop, .stop_context = stop_context,
        .checkpoint_version = checkpoint_version, .mic_source = fileno(source[ASCOLTO_CHANNEL_MIC])};
    app->deferred_replay = &replay;
    app->state = ASCOLTO_STATE_RECORDING;
    /* Batch file I/O, then cancel only the working MIC in paired 20 ms frames.
     * Replay reconstructs AEC from sample zero even when ASR is checkpointed. */
    for (int64_t position = 0; position < job->sample_count; position += ASCOLTO_SAMPLE_RATE) {
        if (should_stop(stop_context)) { result = 1; goto done; }
        int n = (int)(job->sample_count - position > ASCOLTO_SAMPLE_RATE ? ASCOLTO_SAMPLE_RATE : job->sample_count - position);
        float samples[2][ASCOLTO_SAMPLE_RATE] = {{0}};
        for (int ch = ASCOLTO_CHANNEL_SYS; ch >= ASCOLTO_CHANNEL_MIC; ch--) {
            size_t count = fread(samples[ch], sizeof(float), (size_t)n, source[ch]);
            if (count < (size_t)n && ferror(source[ch])) goto done;
            for (size_t i = 0; i < count; i++) if (!isfinite(samples[ch][i])) goto done;
        }
        if (echo) {
            for (int offset = 0; offset < n; offset += ASCOLTO_FRAME_SAMPLES) {
                int count = n - offset;
                if (count > ASCOLTO_FRAME_SAMPLES) count = ASCOLTO_FRAME_SAMPLES;
                replay.position = position + offset + count;
                process_audio_unlocked(app, ASCOLTO_CHANNEL_SYS, samples[ASCOLTO_CHANNEL_SYS] + offset, count);
                if (replay.interrupted) { result = 1; goto done; }
                if (app->transcription_error) goto done;
                float clean[ASCOLTO_FRAME_SAMPLES];
                int produced = ascolto_echo_process(echo, samples[ASCOLTO_CHANNEL_MIC] + offset,
                    samples[ASCOLTO_CHANNEL_SYS] + offset, count, clean);
                if (produced < 0) goto done;
                process_audio_unlocked(app, ASCOLTO_CHANNEL_MIC, clean, produced);
                if (replay.interrupted) { result = 1; goto done; }
                if (app->transcription_error) goto done;
            }
        } else {
            replay.position = position + n;
            for (int ch = ASCOLTO_CHANNEL_SYS; ch >= ASCOLTO_CHANNEL_MIC; ch--) {
                process_audio_unlocked(app, (ascolto_channel_t)ch, samples[ch], n);
                if (replay.interrupted) { result = 1; goto done; }
                if (app->transcription_error) goto done;
            }
        }
        if (replay.position % ASCOLTO_SAMPLE_RATE == 0 &&
            ascolto_deferred_progress(store, job->id, replay.position) != SQLITE_OK) goto done;
    }
    if (echo) {
        float clean[ASCOLTO_FRAME_SAMPLES];
        int count = ascolto_echo_finish(echo, clean);
        if (count < 0) goto done;
        process_audio_unlocked(app, ASCOLTO_CHANNEL_MIC, clean, count);
        if (replay.interrupted) { result = 1; goto done; }
        if (app->transcription_error) goto done;
    }
    ascolto_audio_chunker_flush(&app->sys_chunks, on_audio_chunk, app);
    ascolto_audio_chunker_flush(&app->mic_chunks, on_audio_chunk, app);
    if (replay.interrupted || should_stop(stop_context)) { result = 1; goto done; }
    if (app->transcription_error || replay.ordinal < job->completed_segments) goto done;
    for (int ch = 0; ch < 2; ch++) {
        struct stat final;
        if (fstat(fileno(source[ch]), &final) || final.st_size != original[ch].st_size ||
            final.st_mtimespec.tv_sec != original[ch].st_mtimespec.tv_sec ||
            final.st_mtimespec.tv_nsec != original[ch].st_mtimespec.tv_nsec ||
            final.st_ctimespec.tv_sec != original[ch].st_ctimespec.tv_sec ||
            final.st_ctimespec.tv_nsec != original[ch].st_ctimespec.tv_nsec) goto done;
    }
    if (ascolto_deferred_progress(store, job->id, job->sample_count) != SQLITE_OK) goto done;
    /* Capture owns its end timestamp. Recovery supplies a sample-based timestamp
     * only for a process interrupted before capture could close its session. */
    sqlite3 *db = ascolto_db_sqlite(ascolto_deferred_store_database(store));
    sqlite3_stmt *q = NULL;
    if (sqlite3_prepare_v2(db, "SELECT coalesce(ended_at_ms,started_at_ms+?2),json_set(metadata_json,'$.duration_s',?3,'$.utterances',?4,'$.remote_speakers',?5,'$.transcription_failed',json('false')) FROM sessions WHERE id=?1", -1, &q, NULL) != SQLITE_OK) goto done;
    sqlite3_bind_int64(q, 1, job->session_id);
    sqlite3_bind_int64(q, 2, job->sample_count * 1000 / ASCOLTO_SAMPLE_RATE);
    sqlite3_bind_double(q, 3, (double)job->sample_count / ASCOLTO_SAMPLE_RATE);
    sqlite3_bind_int(q, 4, app->session_utterance_count);
    sqlite3_bind_int(q, 5, app->diarizer.num_speakers);
    int rc = sqlite3_step(q);
    char *metadata = rc == SQLITE_ROW ? strdup((const char *)sqlite3_column_text(q, 1)) : NULL;
    int64_t ended = rc == SQLITE_ROW ? sqlite3_column_int64(q, 0) : 0;
    sqlite3_finalize(q);
    if (!metadata) goto done;
    rc = ascolto_db_session_state(ascolto_deferred_store_database(store), job->session_id, "completed", ended, metadata);
    free(metadata);
    if (rc || ascolto_storage_publish(ascolto_deferred_store_database(store), job->session_id)) goto done;
    result = 0;
done:
    ascolto_echo_destroy(echo);
    app->deferred_replay = NULL;
    app->state = ASCOLTO_STATE_IDLE;
    for (int ch = 0; ch < 2; ch++) if (source[ch]) fclose(source[ch]);
    return result;
}

void ascolto_deferred_finalize_job(ascolto_live_app_t *app, const ascolto_deferred_job_t *job) {
    ascolto_deferred_store_t *store = NULL;
    if (ascolto_deferred_store_open(app->config.config_path, &store)) return;
    int rc = deferred_job_metadata(app, store, job);
    bool archived = false, has_turns = false, retranscription = false;
    sqlite3_stmt *q = NULL;
    sqlite3 *db = ascolto_db_sqlite(ascolto_deferred_store_database(store));
    /* A ready archive in either form: both channel files (new calls) or the
       stereo M4A a job queued before the upgrade may already have written.
       Every ready path must still be readable. */
    if (!rc) rc = sqlite3_prepare_v2(db, "SELECT (SELECT count(*) FROM artifacts WHERE session_id=?1 AND state='ready' AND kind IN ('audio_mic_flac','audio_sys_flac'))=2 OR EXISTS(SELECT 1 FROM artifacts WHERE session_id=?1 AND kind='audio_m4a' AND state='ready'),EXISTS(SELECT 1 FROM utterances WHERE session_id=?1),coalesce(json_extract(?2,'$.native_transcription_source_session'),0)>0,(SELECT group_concat(path,char(10)) FROM artifacts WHERE session_id=?1 AND state='ready' AND kind IN ('audio_m4a','audio_mic_flac','audio_sys_flac'))", -1, &q, NULL);
    char ready_paths[4096] = "";
    if (rc == SQLITE_OK) {
        sqlite3_bind_int64(q, 1, job->session_id);
        sqlite3_bind_text(q, 2, job->metadata_json ? job->metadata_json : "{}", -1, SQLITE_STATIC);
        if (sqlite3_step(q) == SQLITE_ROW) {
            archived = sqlite3_column_int(q, 0); has_turns = sqlite3_column_int(q, 1); retranscription = sqlite3_column_int(q, 2);
            const char *paths = (const char *)sqlite3_column_text(q, 3);
            if (paths && strlen(paths) < sizeof(ready_paths)) snprintf(ready_paths, sizeof(ready_paths), "%s", paths);
            else if (paths) archived = false;
        }
        else rc = -1;
    }
    for (char *path = ready_paths, *next; archived && *path; path = next) {
        next = strchr(path, '\n');
        if (next) *next++ = '\0'; else next = path + strlen(path);
        if (access(path, R_OK)) archived = false;
    }
    sqlite3_finalize(q);
    ascolto_deferred_store_close(store);
    if (rc || !app->files.md_path[0]) return;
    snprintf(app->config.language, sizeof(app->config.language), "%s", job->language);
    if (retranscription) {
        /* A requested new local version does not regenerate notes or upload audio.
         * These paths belong only to its private decoded working copy. */
        unlink(job->mic_path);
        unlink(job->sys_path);
        return;
    }
    /* Recap preferences remain independently opt-in. The worker is launched only
     * after all native transcript checkpoints and exports have succeeded. */
    if (has_turns) ascolto_ai_recap_start(app->config.config_path, app->files.md_path, true);
    /* A prior successful compression may have crashed between the two unlinks.
     * A committed readable archive is authoritative; never overwrite it by
     * attempting compression with just one remaining channel. */
    if (archived) {
        unlink(job->mic_path); unlink(job->sys_path);
        ascolto_ai_task_start(app->config.config_path, app->files.md_path, "automatic_audio");
        return;
    }
    if (app->files.retain_audio) {
        if (ascolto_ai_automatic_enabled(app->config.config_path)) app->config.cloud_recap = false;
        ascolto_archive_finalize(&app->config, job->mic_path, job->sys_path, app->files.m4a_path, app->files.md_path);
    } else {
        unlink(job->mic_path);
        unlink(job->sys_path);
    }
}
