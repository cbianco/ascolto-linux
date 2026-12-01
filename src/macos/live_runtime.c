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
    uint64_t translation_epoch;
};

struct ascolto_live_runtime {
    ascolto_live_app_t *app;
    /* One pipeline per channel: the caller's microphone and the others' system
       audio have separate turn detection and separate caption labels. */
    ascolto_live_worker_t *worker;
    ascolto_live_worker_t *mic_worker;
    struct live_channel sys_channel;
    struct live_channel mic_channel;
    /* Only the two caption workers take this lock. The capture consumer and
       the translation switch never wait for an artifact write. */
    pthread_mutex_t publication_lock;
    ascolto_translation_t *translator;
    char language[16];
    char keywords[4096];
    char directory[512];
    char jsonl_path[1024];
    char md_path[1024];
    FILE *jsonl;
    FILE *md;
    int turns;
    /* Captions are always produced; translation is opt-in per call. */
    bool translate;
    uint64_t translation_epoch; /* Guarded with translate by app->live_lock. */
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
    if (!runtime->app->live_archive.write_failed)
        snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "%s", status ? status : "");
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
    pthread_mutex_lock(&runtime->app->live_lock);
    runtime->app->live_archive.write_failed = true;
    snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "Impossibile salvare la traduzione live");
    pthread_mutex_unlock(&runtime->app->live_lock);
}

static void write_start(ascolto_live_runtime_t *runtime) {
    if (ensure_artifact(runtime)) { write_failure(runtime); return; }
    if (fprintf(runtime->jsonl, "{\"event\":\"live_translation_start\",\"provisional\":true,"
                "\"source_language\":\"auto\",\"target_language\":\"it\","
                "\"start_offset_s\":%.3f,\"model\":\"%s\"}\n",
                runtime->timeline_offset_s, runtime->translator ? "apple" : "unavailable") < 0 ||
        fflush(runtime->jsonl) != 0 || fflush(runtime->md) != 0 || ferror(runtime->md))
        write_failure(runtime);
}

static bool save_caption(ascolto_live_runtime_t *runtime, const char *channel, const char *speaker,
                         double start_s, double end_s, const char *time, const char *source,
                         const char *language, const char *status, const char *translation) {
    if (!runtime->jsonl || !runtime->md) return false;
    off_t md_start = ftello(runtime->md), json_start = ftello(runtime->jsonl);
    if (md_start < 0 || json_start < 0) return false;
    fprintf(runtime->md, "## [%s] %s%s%s\n\n%s\n\n", time, speaker,
            language && language[0] ? " · " : "", language ? language : "", source);
    if (*translation) fprintf(runtime->md, "%s\n\n", translation);
    else if (!strcmp(status, "unavailable")) fputs("_Traduzione non disponibile._\n\n", runtime->md);
    if (fflush(runtime->md) || ferror(runtime->md)) {
        ftruncate(fileno(runtime->md), md_start);
        return false;
    }

    fprintf(runtime->jsonl, "{\"event\":\"live_translation\",\"provisional\":true,"
            "\"channel\":\"%s\",\"speaker\":\"%s\",\"start_s\":%.3f,\"end_s\":%.3f,"
            "\"text\":", channel, speaker, start_s, end_s);
    ascolto_write_json_string(runtime->jsonl, source);
    fputs(",\"language\":", runtime->jsonl);
    ascolto_write_json_string(runtime->jsonl, language && language[0] ? language : "unknown");
    fputs(",\"translation\":{\"target_language\":\"it\",\"text\":", runtime->jsonl);
    ascolto_write_json_string(runtime->jsonl, translation);
    fprintf(runtime->jsonl, ",\"model\":\"%s\",\"status\":\"%s\"}}\n",
            runtime->translator ? "apple" : "unavailable", status);

    if (fflush(runtime->jsonl) || ferror(runtime->jsonl)) {
        ftruncate(fileno(runtime->md), md_start);
        ftruncate(fileno(runtime->jsonl), json_start);
        return false;
    }
    return true;
}

static int transcribe_cb(void *context, const float *pcm, int count,
                         char *text, size_t text_cap,
                         char *language, size_t language_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !runtime->app->whistle || !runtime->app->whistle->loaded) return -1;
    pthread_mutex_lock(&runtime->app->live_lock);
    channel->translation_epoch = runtime->translation_epoch;
    pthread_mutex_unlock(&runtime->app->live_lock);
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

static int translate_cb(void *context, const char *text, const char *source_language,
                        char *translated, size_t translated_cap,
                        char *error, size_t error_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !text) return -1;
    /* Translation is off until the user enables it for this call: the caption
       then carries the original text only. */
    pthread_mutex_lock(&runtime->app->live_lock);
    bool requested = runtime->translate && runtime->translation_epoch == channel->translation_epoch;
    pthread_mutex_unlock(&runtime->app->live_lock);
    if (!requested) return -1;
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
    pthread_mutex_lock(&runtime->app->live_lock);
    if (runtime->translation_epoch == channel->translation_epoch) {
        if (rc == ASCOLTO_TRANSLATION_NOT_INSTALLED || rc == ASCOLTO_TRANSLATION_UNSUPPORTED)
            runtime->app->live_language_missing = true;
        else if (rc == ASCOLTO_TRANSLATION_OK)
            runtime->app->live_language_missing = false;
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    return rc;
}

static void caption_cb(void *context, double start_s, double end_s,
                       const char *source, const char *translated,
                       const char *language, bool translated_ok) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !source || !source[0]) return;
    ascolto_live_app_t *app = runtime->app;
    pthread_mutex_lock(&runtime->publication_lock);
    pthread_mutex_lock(&app->live_lock);
    bool requested = runtime->translate && runtime->translation_epoch == channel->translation_epoch;
    bool writable = !runtime->app->live_archive.write_failed;
    pthread_mutex_unlock(&app->live_lock);

    const char *translation = requested && translated_ok && translated ? translated : "";
    const char *status = !requested ? "not_requested" : *translation ? "ok" : "unavailable";
    const char *speaker = channel->mic ? "Io" : "Altri";
    char time[16];
    timestamp(start_s + runtime->timeline_offset_s, time, sizeof(time));
    bool saved = writable && save_caption(runtime, channel->mic ? "MIC" : "SYS", speaker,
                                          start_s, end_s, time, source, language, status, translation);
    if (writable && !saved) write_failure(runtime);

    /* A whole turn is the unit of publication, including its panel copy. */
    char block[8192];
    snprintf(block, sizeof(block), "[%s] %s%s%s%s\n%s%s%s\n\n", time, speaker,
             language && *language ? " · " : "", language ? language : "",
             !strcmp(status, "unavailable") ? " · unavailable" : "",
             source, *translation ? "\n→ " : "", translation);
    size_t length = strlen(block);
    int64_t end = saved ? ftello(runtime->jsonl) : 0;
    pthread_mutex_lock(&app->live_lock);
    size_t used = strlen(app->live_text);
    if (saved && end > 0 && (app->live_archive.end > 0 || used + length >= sizeof(app->live_text)))
        app->live_archive.end = end;
    ascolto_live_text_append(app->live_text, sizeof(app->live_text), &used, block);
    if (saved) {
        runtime->turns++;
        snprintf(app->live_status, sizeof(app->live_status), runtime->translate ? "Traduzione live · %d turni"
                                                                               : "Trascrizione live · %d turni",
                 runtime->turns);
    }
    pthread_mutex_unlock(&app->live_lock);
    pthread_mutex_unlock(&runtime->publication_lock);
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
    /* The transport object is immutable for the session. Its helper process
       is launched lazily by the first enabled request. */
    if (ascolto_translation_default_helper(helper, sizeof(helper)) == 0)
        runtime->translator = ascolto_translation_create(helper);
    runtime->sys_channel.runtime = runtime;
    runtime->mic_channel.runtime = runtime;
    runtime->mic_channel.mic = true;
    if (pthread_mutex_init(&runtime->publication_lock, NULL) != 0) {
        ascolto_translation_destroy(runtime->translator);
        free(runtime);
        return NULL;
    }
    runtime->worker = ascolto_live_worker_create(NULL, ASCOLTO_SAMPLE_RATE * 2,
                                                transcribe_cb, translate_cb, caption_cb, &runtime->sys_channel);
    runtime->mic_worker = ascolto_live_worker_create(NULL, ASCOLTO_SAMPLE_RATE * 2,
                                                    transcribe_cb, translate_cb, caption_cb, &runtime->mic_channel);
    if (!runtime->worker || !runtime->mic_worker) {
        ascolto_live_worker_destroy(runtime->worker);
        ascolto_live_worker_destroy(runtime->mic_worker);
        pthread_mutex_destroy(&runtime->publication_lock);
        ascolto_translation_destroy(runtime->translator);
        set_status(runtime, "Impossibile avviare la traduzione live");
        free(runtime);
        return NULL;
    }
    pthread_mutex_lock(&app->live_lock);
    app->live_archive = (ascolto_live_archive_snapshot_t){0};
    app->live_active = true;
    app->live_language_missing = false;
    /* Turning translation off and on keeps the call's earlier turns: only a new
       session starts with an empty panel. */
    snprintf(app->live_status, sizeof(app->live_status), "%s",
             !runtime->translate ? "Trascrizione live attiva" :
             runtime->translator ? "Traduzione live attiva" : "Motore di traduzione non disponibile");
    pthread_mutex_unlock(&app->live_lock);
    write_start(runtime);
    pthread_mutex_lock(&app->live_lock);
    snprintf(app->live_archive.path, sizeof(app->live_archive.path), "%s", runtime->jsonl_path);
    app->live_archive.end = 0;
    pthread_mutex_unlock(&app->live_lock);

    if (ascolto_live_worker_start(runtime->worker) || ascolto_live_worker_start(runtime->mic_worker)) {
        ascolto_live_worker_destroy(runtime->worker);
        ascolto_live_worker_destroy(runtime->mic_worker);
        pthread_mutex_destroy(&runtime->publication_lock);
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
    if (!runtime) return;
    pthread_mutex_lock(&runtime->app->live_lock);
    if (runtime->translate != enabled) {
        runtime->translate = enabled;
        runtime->translation_epoch++;
        runtime->app->live_language_missing = false;
        if (!runtime->app->live_archive.write_failed) {
            const char *status = !enabled ? "Trascrizione live attiva" :
                runtime->translator ? "Traduzione live attiva" : "Motore di traduzione non disponibile";
            snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "%s", status);
        }
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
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
    pthread_mutex_destroy(&runtime->publication_lock);
    ascolto_translation_destroy(runtime->translator);
    int json_error = runtime->jsonl ? fclose(runtime->jsonl) : 0;
    int md_error = runtime->md ? fclose(runtime->md) : 0;
    if (json_error || md_error) write_failure(runtime);
    pthread_mutex_lock(&runtime->app->live_lock);
    runtime->app->live_active = false;
    runtime->app->live_language_missing = false;
    if (!runtime->app->live_archive.write_failed)
        snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "Traduzione live terminata");
    pthread_mutex_unlock(&runtime->app->live_lock);
    free(runtime);
}
