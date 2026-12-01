#include "ascolto.h"
#include "ascolto/filesystem.h"
#include "ascolto/json.h"
#include "ascolto/live_translation.h"
#include "ascolto/translation.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* What one pipeline needs to caption its own channel. */
struct live_channel {
    ascolto_live_runtime_t* runtime;
    bool mic;
};

struct ascolto_live_runtime {
    ascolto_live_app_t *app;
    /* One pipeline per channel: the caller's microphone and the others' system
       audio have separate turn detection and separate caption labels. */
    ascolto_live_worker_t *worker;
    ascolto_live_worker_t *mic_worker;
    struct live_channel* sys_channel;
    struct live_channel* mic_channel;
    ascolto_translation_t *translator;
    char language[16];
    char keywords[4096];
    char directory[512];
    char jsonl_path[1024];
    char md_path[1024];
    FILE *jsonl;
    FILE *md;
    int turns;
    bool write_failed; /* Persistent: reported once, capture keeps running. */
    /* Captions are always produced; translation is opt-in per call. */
    bool translate;
    /* Recording time the runtime started at. Its own segment times count from
       the first sample it saw, so a reader needs this to place them. */
    double timeline_offset_s;
};

/* The runtime can start at session start or mid-call. At session start the
 * chunkers are reset after this runs, so the offset is zero; mid-call it is the
 * call audio already captured, which the runtime never sees. */
static double recording_offset_s(const ascolto_live_app_t *app) {
    if (!app || app->state != ASCOLTO_STATE_RECORDING) return 0.0;
    int64_t samples = app->sys_chunks.total_samples_processed +
                      app->pending_audio_count[ASCOLTO_CHANNEL_SYS];
    return samples > 0 ? (double)samples / ASCOLTO_SAMPLE_RATE : 0.0;
}

static void set_status(ascolto_live_runtime_t *runtime, const char *status) {
    if (!runtime) return;
    pthread_mutex_lock(&runtime->app->live_lock);
    snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "%s", status ? status : "");
    pthread_mutex_unlock(&runtime->app->live_lock);
}

static void append_live_turn(ascolto_live_runtime_t *runtime, bool mic, double start_s,
                             double end_s, const char *language, const char *source,
                             const char *translated, bool translated_ok) {
    if (!runtime || !source || !source[0]) return;
    /* The panel shows the detected language on the header and a failed
       translation is a status, never text: a localized UI must not show an
       Italian sentence where a translation goes. */
    const char *translation = translated_ok && translated && translated[0] ? translated : NULL;
    pthread_mutex_lock(&runtime->app->live_lock);
    ascolto_live_turns_append(&runtime->app->live_turns,
                              mic ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS,
                              start_s, end_s, language, source, translation);
    pthread_mutex_unlock(&runtime->app->live_lock);
}

static void timestamp(double seconds, char *out, size_t cap) {
    unsigned long total = seconds > 0 ? (unsigned long)(seconds + 0.5) : 0;
    snprintf(out, cap, "%02lu:%02lu", total / 60, total % 60);
}

static int ensure_artifact(ascolto_live_runtime_t *runtime) {
    if (runtime->jsonl && runtime->md) return 0;
    if (!runtime->directory[0]) return -1;
    if (ascolto_mkdir_p(runtime->directory)) return -1;
    chmod(runtime->directory, 0700);
    snprintf(runtime->jsonl_path, sizeof(runtime->jsonl_path),
             "%s/live-translation.jsonl", runtime->directory);
    snprintf(runtime->md_path, sizeof(runtime->md_path),
             "%s/live-translation.md", runtime->directory);
    int new_file = access(runtime->md_path, F_OK) != 0;
    runtime->jsonl = fopen(runtime->jsonl_path, "a");
    runtime->md = fopen(runtime->md_path, "a");
    if (!runtime->jsonl || !runtime->md) {
        if (runtime->jsonl) fclose(runtime->jsonl);
        if (runtime->md) fclose(runtime->md);
        runtime->jsonl = runtime->md = NULL;
        return -1;
    }
    chmod(runtime->jsonl_path, 0600);
    chmod(runtime->md_path, 0600);
    if (new_file) fprintf(runtime->md, "# Live translation\n\n");
    return 0;
}

static void write_failure(ascolto_live_runtime_t *runtime) {
    if (!runtime) return;
    runtime->write_failed = true;
    set_status(runtime, "Impossibile salvare la traduzione live");
}

static void write_start(ascolto_live_runtime_t *runtime) {
    if (ensure_artifact(runtime)) { write_failure(runtime); return; }
    if (fprintf(runtime->jsonl, "{\"event\":\"live_translation_start\",\"provisional\":true,"
                "\"source_language\":\"auto\",\"target_language\":\"it\","
                "\"start_offset_s\":%.3f,\"model\":\"%s\"}\n",
                runtime->timeline_offset_s, runtime->translator ? "apple" : "unavailable") < 0 ||
        fflush(runtime->jsonl) != 0) write_failure(runtime);
}

/* Returns whether the caption reached both artifacts; the display is written
 * either way, because losing the panel does not help a broken disk. */
static bool write_caption(ascolto_live_runtime_t *runtime, bool mic, double start_s, double end_s,
                          const char *source, const char *translated,
                          const char *language, bool translated_ok) {
    if (ensure_artifact(runtime)) {
        write_failure(runtime);
        return false;
    }
    char time[16];
    timestamp(start_s, time, sizeof(time));
    fprintf(runtime->jsonl, "{\"event\":\"live_translation\",\"provisional\":true,"
            "\"channel\":\"%s\",\"speaker\":\"%s\",\"start_s\":%.3f,\"end_s\":%.3f,"
            "\"text\":", mic ? "MIC" : "SYS", mic ? "Io" : "Altri", start_s, end_s);
    ascolto_write_json_string(runtime->jsonl, source);
    fprintf(runtime->jsonl, ",\"language\":");
    ascolto_write_json_string(runtime->jsonl, language && language[0] ? language : "unknown");
    fprintf(runtime->jsonl, ",\"translation\":{\"target_language\":\"it\",\"text\":");
    ascolto_write_json_string(runtime->jsonl, translated ? translated : "");
    fprintf(runtime->jsonl, ",\"model\":\"%s\",\"status\":\"%s\"}}\n",
            runtime->translator ? "apple" : "unavailable",
            translated_ok ? "ok" : "unavailable");
    bool ok = fflush(runtime->jsonl) == 0;

    if (fprintf(runtime->md, "## [%s] %s%s%s\n\n%s\n\n", time, mic ? "Io" : "Altri",
                language && language[0] ? " · " : "", language ? language : "", source) < 0)
        ok = false;
    if (translated_ok && translated && translated[0]) {
        if (fprintf(runtime->md, "%s\n\n", translated) < 0) ok = false;
    } else if (fprintf(runtime->md, "_Traduzione non disponibile._\n\n") < 0) {
        ok = false;
    }
    if (fflush(runtime->md) != 0) ok = false;
    if (!ok) write_failure(runtime);

    /* The same range the JSONL event above records, on the recording timeline. */
    append_live_turn(runtime, mic, start_s, end_s, language, source, translated, translated_ok);
    if (!ok) return false;
    runtime->turns++;
    char status[128];
    snprintf(status, sizeof(status), runtime->translate ? "Traduzione live · %d turni"
                                                        : "Trascrizione live · %d turni", runtime->turns);
    set_status(runtime, status);
    return true;
}

static int transcribe_cb(void *context, const float *pcm, int count,
                         char *text, size_t text_cap,
                         char *language, size_t language_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !runtime->app->whistle || !runtime->app->whistle->loaded) return -1;
    ascolto_transcript_result_t result = {0};
    pthread_mutex_t *engine = runtime->app->asr_mutex ? runtime->app->asr_mutex
                                                     : &runtime->app->asr_lock;
    pthread_mutex_lock(engine);
    int rc = ascolto_whistle_transcribe(runtime->app->whistle, pcm, count,
                                        runtime->language,
                                        runtime->keywords[0] ? runtime->keywords : NULL,
                                        true, &result);
    pthread_mutex_unlock(engine);
    if (rc < 0) return -1;
    snprintf(text, text_cap, "%s", result.text);
    snprintf(language, language_cap, "%s", result.language);
    return 0;
}

static void mark_language_missing(ascolto_live_runtime_t *runtime, bool missing) {
    if (!runtime) return;
    pthread_mutex_lock(&runtime->app->live_lock);
    runtime->app->live_language_missing = missing;
    pthread_mutex_unlock(&runtime->app->live_lock);
}

static int translate_cb(void *context, const char *text, const char *source_language,
                        char *translated, size_t translated_cap,
                        char *error, size_t error_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !text) return -1;
    /* Translation is off until the user enables it for this call: the caption
       then carries the original text only. */
    if (!runtime->translate) return -1;
    if (source_language && (!strncmp(source_language, "it", 2) || !strcmp(source_language, "it"))) {
        snprintf(translated, translated_cap, "%s", text);
        return 0;
    }
    if (!runtime->translator) {
        if (error && error_cap) snprintf(error, error_cap, "translator_unavailable");
        return -1;
    }
    int rc = ascolto_translation_translate(runtime->translator, text,
                                           source_language && source_language[0] ? source_language : "en",
                                           "it", translated, translated_cap, error, error_cap);
    /* A missing pack keeps the original readable; the panel explains it once.
       A later successful turn clears the badge when the pack became usable. */
    if (rc == ASCOLTO_TRANSLATION_NOT_INSTALLED || rc == ASCOLTO_TRANSLATION_UNSUPPORTED)
        mark_language_missing(runtime, true);
    else if (rc == ASCOLTO_TRANSLATION_OK)
        mark_language_missing(runtime, false);
    return rc;
}

static void caption_cb(void *context, double start_s, double end_s,
                       const char *source, const char *translated,
                       const char *language, bool translated_ok) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !source || !source[0]) return;
    write_caption(runtime, channel->mic, start_s, end_s, source, translated, language, translated_ok);
}

ascolto_live_runtime_t *ascolto_live_runtime_start(ascolto_live_app_t *app) {
    if (!app || !app->files.md_path[0]) return NULL;
    ascolto_live_runtime_t *runtime = calloc(1, sizeof(*runtime));
    if (!runtime) return NULL;
    runtime->app = app;
    runtime->timeline_offset_s = recording_offset_s(app);
    snprintf(runtime->language, sizeof(runtime->language), "%s",
             app->config.language[0] ? app->config.language : "auto");
    ascolto_config_load_keywords(&app->config, runtime->keywords, sizeof(runtime->keywords));
    ascolto_keywords_append_attendees(runtime->keywords, sizeof(runtime->keywords),
                                      app->call_meta.calendar_attendees);
    char parent[512];
    snprintf(parent, sizeof(parent), "%s", app->files.md_path);
    char *slash = strrchr(parent, '/');
    if (!slash) {
        set_status(runtime, "Cartella della call non disponibile");
        free(runtime);
        return NULL;
    }
    *slash = '\0';
    snprintf(runtime->directory, sizeof(runtime->directory), "%s/Live-translation", parent);

    runtime->translate = app->config.live_translation;
    char helper[1024];
    if (runtime->translate && ascolto_translation_default_helper(helper, sizeof(helper)) == 0)
        runtime->translator = ascolto_translation_create(helper);
    runtime->sys_channel = calloc(1, sizeof(*runtime->sys_channel));
    runtime->mic_channel = calloc(1, sizeof(*runtime->mic_channel));
    if (runtime->sys_channel) { runtime->sys_channel->runtime = runtime; runtime->sys_channel->mic = false; }
    if (runtime->mic_channel) { runtime->mic_channel->runtime = runtime; runtime->mic_channel->mic = true; }
    if (runtime->sys_channel)
        runtime->worker = ascolto_live_worker_create(NULL, ASCOLTO_SAMPLE_RATE * 2,
                                                     transcribe_cb, translate_cb, caption_cb,
                                                     runtime->sys_channel);
    if (runtime->mic_channel)
        runtime->mic_worker = ascolto_live_worker_create(NULL, ASCOLTO_SAMPLE_RATE * 2,
                                                         transcribe_cb, translate_cb, caption_cb,
                                                         runtime->mic_channel);
    if (!runtime->worker || !runtime->mic_worker) {
        if (runtime->worker) ascolto_live_worker_destroy(runtime->worker);
        if (runtime->mic_worker) ascolto_live_worker_destroy(runtime->mic_worker);
        free(runtime->sys_channel);
        free(runtime->mic_channel);
        ascolto_translation_destroy(runtime->translator);
        set_status(runtime, "Impossibile avviare la traduzione live");
        free(runtime);
        return NULL;
    }
    pthread_mutex_lock(&app->live_lock);
    app->live_active = true;
    app->live_language_missing = false;
    /* Turning translation off and on keeps the call's earlier turns: only a new
       session starts with an empty panel. */
    snprintf(app->live_status, sizeof(app->live_status), "%s",
             runtime->translator ? "Traduzione live attiva" : "Motore di traduzione non disponibile");
    pthread_mutex_unlock(&app->live_lock);
    write_start(runtime);

    if (ascolto_live_worker_start(runtime->worker) || ascolto_live_worker_start(runtime->mic_worker)) {
        ascolto_live_worker_destroy(runtime->worker);
        ascolto_live_worker_destroy(runtime->mic_worker);
        free(runtime->sys_channel);
        free(runtime->mic_channel);
        ascolto_translation_destroy(runtime->translator);
        if (runtime->jsonl) fclose(runtime->jsonl);
        if (runtime->md) fclose(runtime->md);
        pthread_mutex_lock(&app->live_lock);
        app->live_active = false;
        snprintf(app->live_status, sizeof(app->live_status), "Impossibile avviare la traduzione live");
        pthread_mutex_unlock(&app->live_lock);
        free(runtime);
        return NULL;
    }
    return runtime;
}

/* Turns translation on or off for the open call without losing its captions. */
void ascolto_live_runtime_set_translation(ascolto_live_runtime_t *runtime, bool enabled) {
    if (!runtime || runtime->translate == enabled) return;
    runtime->translate = enabled;
    if (enabled && !runtime->translator) {
        char helper[1024];
        if (ascolto_translation_default_helper(helper, sizeof(helper)) == 0)
            runtime->translator = ascolto_translation_create(helper);
    }
    set_status(runtime, enabled && runtime->translator ? "Traduzione live attiva"
                                                       : enabled ? "Motore di traduzione non disponibile"
                                                                 : "Trascrizione live attiva");
}

const char *ascolto_live_runtime_keywords(const ascolto_live_runtime_t *runtime) {
    return runtime ? runtime->keywords : "";
}

void ascolto_live_runtime_feed(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                               const float *samples, int count) {
    ascolto_live_worker_t *worker = NULL;
    if (!runtime) return;
    worker = channel == ASCOLTO_CHANNEL_MIC ? runtime->mic_worker : runtime->worker;
    if (!worker) return;
    int accepted = ascolto_live_worker_feed(worker, samples, count);
    if (accepted < count) set_status(runtime, "Traduzione live · audio in ritardo");
}

void ascolto_live_runtime_stop(ascolto_live_runtime_t *runtime) {
    if (!runtime) return;
    ascolto_live_worker_stop(runtime->worker);
    ascolto_live_worker_destroy(runtime->worker);
    if (runtime->mic_worker) {
        ascolto_live_worker_stop(runtime->mic_worker);
        ascolto_live_worker_destroy(runtime->mic_worker);
    }
    free(runtime->sys_channel);
    free(runtime->mic_channel);
    ascolto_translation_destroy(runtime->translator);
    if (runtime->jsonl) fclose(runtime->jsonl);
    if (runtime->md) fclose(runtime->md);
    pthread_mutex_lock(&runtime->app->live_lock);
    runtime->app->live_active = false;
    runtime->app->live_language_missing = false;
    snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "Traduzione live terminata");
    pthread_mutex_unlock(&runtime->app->live_lock);
    free(runtime);
}
