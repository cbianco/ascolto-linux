#include "ascolto.h"
#include "ascolto/echo.h"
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
    uint64_t epoch;
    int translation_rc;
};

/* One translation request for a turn whose text is final for this attempt. */
typedef struct {
    uint32_t ordinal;
    uint64_t epoch;
    ascolto_channel_t channel;
    char text[ASCOLTO_LIVE_TURN_TEXT_MAX];
    char language[ASCOLTO_LIVE_TURN_LANGUAGE_MAX];
} live_translation_request_t;

struct ascolto_live_runtime {
    ascolto_live_app_t *app;
    /* One pipeline per channel: the caller's microphone and the others' system
       audio have separate turn detection and separate caption labels. */
    ascolto_live_worker_t *worker;
    ascolto_live_worker_t *mic_worker;
    struct live_channel* sys_channel;
    struct live_channel* mic_channel;
    ascolto_translation_t *translator;
    /* Test seam: production leaves these NULL and uses the Apple translator. */
    ascolto_live_translate_test_cb_t test_translate;
    void *test_translate_context;
    char language[16];
    char keywords[4096];
    char directory[512];
    char jsonl_path[1024];
    char md_path[1024];
    FILE *jsonl;
    FILE *md;
    int turns;
    int64_t archive_segment;
    uint64_t translation_epoch; /* With translate, guarded by live_lock. */
    /* Captions are always produced; translation is opt-in per call. */
    bool translate;
    /* Recording time the runtime started at. Its own segment times count from
       the first sample it saw, so a reader needs this to place them. */
    double timeline_offset_s;

    /* Refinement tier. The model is injected and never loaded here; without one
       there is no thread, no audio history and the output is exactly as before. */
    ascolto_live_refiner_t refiner;
    bool has_refiner;
    ascolto_live_ring_t *ring[2];
    pthread_mutex_t ring_lock;
    /* Line-level guard around every JSONL/Markdown write: three threads write. */
    pthread_mutex_t artifact_lock;
    pthread_mutex_t refine_lock;
    pthread_cond_t refine_condition;
    pthread_t refine_thread;
    bool refine_started;
    bool refine_stopping;
    /* Stop first freezes new windows while capture flushes its last captions,
       then drains one last window per dirty channel after the one in flight. */
    bool refine_stop_pending;
    int next_channel;
    /* A caption only marks its channel dirty; the window is planned when the
       thread takes it, so a newer caption never discards a pending window. */
    bool dirty[2];
    /* Highest ordinal covered by a completed attempt, per channel. Ordinals
       grow in timeline order, so the next unattempted turn is the one after. */
    uint32_t attempted_through[2];
    /* Start of the first turn that may still be refined, per channel: a turn
       before this watermark is final and never changes again. */
    double final_before_s[2];

    /* Live echo cancellation: with speakers and a microphone in the same room
       the others' voice comes back on the microphone. Only the live lanes see
       the cancelled microphone; capture, raw files and archives stay original.
       Capture feeds each SYS block before its MIC block of the same length. */
    ascolto_echo_t *echo;
    float echo_reference[ASCOLTO_FRAME_SAMPLES];
    int echo_reference_count;
};

static int channel_index(ascolto_channel_t channel) {
    return channel == ASCOLTO_CHANNEL_MIC ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS;
}

static void schedule_refinement(ascolto_live_runtime_t *runtime, ascolto_channel_t channel);
static void *refine_main(void *argument);
static void runtime_free(ascolto_live_runtime_t *runtime);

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
    if (!runtime->app->live_turns.write_failed)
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
    if (!runtime->jsonl || !runtime->md || fseeko(runtime->jsonl, 0, SEEK_END)) {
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
    pthread_mutex_lock(&runtime->app->live_lock);
    runtime->app->live_turns.write_failed = true;
    snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "Impossibile salvare la traduzione live");
    pthread_mutex_unlock(&runtime->app->live_lock);
}

static bool flush_event(ascolto_live_runtime_t *runtime) {
    if (ferror(runtime->jsonl) || fflush(runtime->jsonl) != 0) {
        write_failure(runtime);
        return false;
    }
    pthread_mutex_lock(&runtime->app->live_lock);
    ascolto_live_turns_t *store = &runtime->app->live_turns;
    snprintf(store->archive_path, sizeof(store->archive_path), "%s", runtime->jsonl_path);
    store->archive_revision++;
    pthread_mutex_unlock(&runtime->app->live_lock);
    return true;
}

static void write_start(ascolto_live_runtime_t *runtime) {
    pthread_mutex_lock(&runtime->artifact_lock);
    if (ensure_artifact(runtime)) {
        write_failure(runtime);
        pthread_mutex_unlock(&runtime->artifact_lock);
        return;
    }
    runtime->archive_segment = ftello(runtime->jsonl);
    if (fprintf(runtime->jsonl, "{\"event\":\"live_translation_start\",\"provisional\":true,"
                "\"source_language\":\"auto\",\"target_language\":\"it\","
                "\"start_offset_s\":%.3f,\"model\":\"%s\"}\n",
                runtime->timeline_offset_s, runtime->translator ? "apple" : "unavailable") < 0) write_failure(runtime);
    else flush_event(runtime);
    pthread_mutex_unlock(&runtime->artifact_lock);
}

/* The Markdown is a derived view: final text only, appended once per turn in
 * global start order. Drafts stay in the JSONL and the panel until final. */
static bool write_markdown_block(FILE *file, double start, bool mic, const char *language,
                                 const char *source, const char *translation, bool requested) {
    char time[16];
    timestamp(start, time, sizeof(time));
    if (fprintf(file, "## [%s] %s%s%s\n\n%s\n\n", time, mic ? "Io" : "Altri",
                *language ? " · " : "", language, source) < 0)
        return false;
    if (*translation) {
        if (fprintf(file, "%s\n\n", translation) < 0) return false;
    } else if (requested && fprintf(file, "_Traduzione non disponibile._\n\n") < 0) {
        return false;
    }
    return true;
}

typedef struct { FILE *file; bool failed; } markdown_export_t;

static bool export_archived_turn(void *context, const ascolto_live_archive_row_t *row) {
    markdown_export_t *out = context;
    if (*row->text && !write_markdown_block(out->file, row->start_s, row->mic, row->language,
            row->text, row->translation, strcmp(row->status, "not_requested") != 0))
        out->failed = true;
    return !out->failed;
}

/* Once both channels drain, rebuild the final chronology including late and
   evicted turns. The in-progress Markdown remains available during the export. */
static bool finalize_markdown(ascolto_live_runtime_t *runtime) {
    char temporary[1100];
    snprintf(temporary, sizeof(temporary), "%s.XXXXXX", runtime->md_path);
    int fd = mkstemp(temporary);
    if (fd < 0) return false;
    FILE *file = fdopen(fd, "w");
    if (!file) { close(fd); unlink(temporary); return false; }
    markdown_export_t out = {.file = file};
    bool ok = fputs("# Live translation\n\n", file) >= 0 &&
              ascolto_live_archive_read(runtime->jsonl_path, export_archived_turn, &out) == 0 &&
              !out.failed;
    if (fclose(file)) ok = false;
    if (ok && rename(temporary, runtime->md_path) == 0) return true;
    unlink(temporary);
    return false;
}

static void sort_turns_by_start(const ascolto_live_turns_t *turns, int *order, int count) {
    for (int index = 0; index < count; index++) {
        order[index] = index;
        int position = index;
        while (position > 0 &&
               turns->turns[order[position - 1]].start_s >
                   turns->turns[order[position]].start_s) {
            int swap = order[position - 1];
            order[position - 1] = order[position];
            order[position] = swap;
            position--;
        }
    }
}

/* The caller serializes artifacts. A stalled stream must leave panel snapshots available. */
static void flush_markdown_locked(ascolto_live_runtime_t *runtime) {
    if (!runtime) return;
    if (ensure_artifact(runtime)) {
        write_failure(runtime);
        return;
    }
    ascolto_live_turns_t snapshot;
    pthread_mutex_lock(&runtime->app->live_lock);
    snapshot = runtime->app->live_turns;
    pthread_mutex_unlock(&runtime->app->live_lock);
    int order[ASCOLTO_LIVE_TURNS_MAX];
    sort_turns_by_start(&snapshot, order, snapshot.count);
    for (int i = 0; i < snapshot.count; ++i) {
        ascolto_live_turn_t *turn = &snapshot.turns[order[i]];
        if (turn->exported) continue;
        if (!turn->settled) break;
        if (!write_markdown_block(runtime->md, turn->start_s + turn->recording_offset_s, turn->channel == ASCOLTO_CHANNEL_MIC,
                                  turn->language, turn->text, turn->translation, turn->translation_state != ASCOLTO_LIVE_TRANSLATION_OFF) || fflush(runtime->md)) {
            write_failure(runtime);
            break;
        }
        pthread_mutex_lock(&runtime->app->live_lock);
        ascolto_live_turn_t *current = ascolto_live_turns_find(&runtime->app->live_turns, turn->channel, turn->ordinal);
        if (current) current->exported = true;
        pthread_mutex_unlock(&runtime->app->live_lock);
    }
}

static void flush_markdown(ascolto_live_runtime_t *runtime) {
    if (!runtime) return;
    pthread_mutex_lock(&runtime->artifact_lock);
    flush_markdown_locked(runtime);
    pthread_mutex_unlock(&runtime->artifact_lock);
}

static const char *translation_status(int result) {
    if (result == ASCOLTO_TRANSLATION_NOT_INSTALLED) return "not_installed";
    if (result == ASCOLTO_TRANSLATION_UNSUPPORTED) return "unsupported";
    return "unavailable";
}

static uint32_t write_caption(struct live_channel *channel, double start_s, double end_s,
                              const char *source, const char *translated,
                              const char *language, bool translated_ok,
                              live_translation_request_t *evicted) {
    ascolto_live_runtime_t *runtime = channel->runtime;
    bool mic = channel->mic;
    ascolto_channel_t side = mic ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS;
    pthread_mutex_lock(&runtime->artifact_lock);
    pthread_mutex_lock(&runtime->app->live_lock);
    ascolto_live_turns_t *store = &runtime->app->live_turns;
    if (store->count == ASCOLTO_LIVE_TURNS_MAX) {
        ascolto_live_turn_t *old = &store->turns[0];
        if (old->translation_state == ASCOLTO_LIVE_TRANSLATION_WAITING) {
            evicted->ordinal = old->ordinal;
            evicted->epoch = old->translation_epoch;
            evicted->channel = old->channel;
            snprintf(evicted->text, sizeof(evicted->text), "%s", old->text);
            snprintf(evicted->language, sizeof(evicted->language), "%s", old->language);
        }
    }
    bool requested = runtime->translate && runtime->translation_epoch == channel->epoch;
    bool ok = requested && translated_ok && translated && *translated;
    uint32_t ordinal = ascolto_live_turns_append(store, side, start_s, end_s, language, source, ok ? translated : NULL);
    ascolto_live_turn_t *turn = ascolto_live_turns_find(store, side, ordinal);
    if (turn) {
        turn->settled = !runtime->has_refiner;
        turn->archive_segment = runtime->archive_segment;
        turn->recording_offset_s = runtime->timeline_offset_s;
        turn->translation_epoch = channel->epoch;
        turn->translation_state = !requested ? ASCOLTO_LIVE_TRANSLATION_OFF :
            runtime->has_refiner ? ASCOLTO_LIVE_TRANSLATION_WAITING : ASCOLTO_LIVE_TRANSLATION_FINISHED;
    }
    if (requested && !runtime->has_refiner) {
        if (ok) runtime->app->live_language_missing = false;
        else if (channel->translation_rc == ASCOLTO_TRANSLATION_NOT_INSTALLED ||
                 channel->translation_rc == ASCOLTO_TRANSLATION_UNSUPPORTED)
            runtime->app->live_language_missing = true;
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    if (ensure_artifact(runtime)) {
        write_failure(runtime);
        pthread_mutex_unlock(&runtime->artifact_lock);
        return ordinal;
    }
    fprintf(runtime->jsonl, "{\"event\":\"live_translation\",\"provisional\":true,"
            "\"channel\":\"%s\",\"speaker\":\"%s\",\"turn\":%u,"
            "\"start_s\":%.3f,\"end_s\":%.3f,\"text\":",
            mic ? "MIC" : "SYS", mic ? "Io" : "Altri", ordinal, start_s, end_s);
    ascolto_write_json_string(runtime->jsonl, source);
    fprintf(runtime->jsonl, ",\"language\":");
    ascolto_write_json_string(runtime->jsonl, language && language[0] ? language : "unknown");
    fprintf(runtime->jsonl, ",\"translation\":{\"target_language\":\"it\",\"text\":");
    ascolto_write_json_string(runtime->jsonl, ok ? translated : "");
    const char *status = !requested ? "not_requested" : runtime->has_refiner ? "pending" :
                         ok ? "ok" : translation_status(channel->translation_rc);
    fprintf(runtime->jsonl, ",\"model\":\"%s\",\"status\":\"%s\"}}\n",
            runtime->translator ? "apple" : "unavailable",
            status);
    if (!flush_event(runtime)) {
        pthread_mutex_unlock(&runtime->artifact_lock);
        return ordinal;
    }
    flush_markdown_locked(runtime);
    runtime->turns++;
    char message[128];
    snprintf(message, sizeof(message), requested ? "Traduzione live · %d turni"
                                                        : "Trascrizione live · %d turni", runtime->turns);
    set_status(runtime, message);
    pthread_mutex_unlock(&runtime->artifact_lock);
    return ordinal;
}

/* One event per completed refinement, whatever its outcome: a failed correction
 * is a fact worth measuring and never removes text. `turns` lists only the
 * turns whose text actually changed. */
static void write_refined(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                          double start_s, double end_s, const char *text, const char *language,
                          const char *status, const ascolto_live_turn_text_t *turns,
                          int turn_count) {
    if (!runtime) return;
    pthread_mutex_lock(&runtime->artifact_lock);
    if (ensure_artifact(runtime)) {
        write_failure(runtime);
        pthread_mutex_unlock(&runtime->artifact_lock);
        return;
    }
    FILE *jsonl = runtime->jsonl;
    fprintf(jsonl, "{\"event\":\"refined\",\"channel\":\"%s\","
            "\"window_start_s\":%.3f,\"window_end_s\":%.3f,\"turns\":[",
            channel == ASCOLTO_CHANNEL_MIC ? "MIC" : "SYS", start_s, end_s);
    for (int index = 0; index < turn_count; index++) {
        fprintf(jsonl, "%s{\"turn\":%u,\"text\":", index ? "," : "", turns[index].ordinal);
        ascolto_write_json_string(jsonl, turns[index].text);
        fprintf(jsonl, "}");
    }
    fprintf(jsonl, "],\"text\":");
    ascolto_write_json_string(jsonl, text ? text : "");
    fprintf(jsonl, ",\"model\":");
    ascolto_write_json_string(jsonl, runtime->refiner.model ? runtime->refiner.model : "unknown");
    fprintf(jsonl, ",\"language\":");
    ascolto_write_json_string(jsonl, language && language[0] ? language : "unknown");
    fprintf(jsonl, ",\"status\":\"%s\"}\n", status);
    flush_event(runtime);
    pthread_mutex_unlock(&runtime->artifact_lock);
}

/* One event per translation request, whatever its outcome: a failed translation
 * is measurable and never removes the source text. */
static void write_translated(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                             uint32_t ordinal, const char *source, const char *translation,
                             const char *status) {
    if (!runtime) return;
    pthread_mutex_lock(&runtime->artifact_lock);
    if (ensure_artifact(runtime)) {
        write_failure(runtime);
        pthread_mutex_unlock(&runtime->artifact_lock);
        return;
    }
    fprintf(runtime->jsonl, "{\"event\":\"translated\",\"channel\":\"%s\",\"turn\":%u,"
            "\"source\":", channel == ASCOLTO_CHANNEL_MIC ? "MIC" : "SYS", ordinal);
    ascolto_write_json_string(runtime->jsonl, source ? source : "");
    fprintf(runtime->jsonl, ",\"translation\":{\"target_language\":\"it\",\"text\":");
    ascolto_write_json_string(runtime->jsonl, translation ? translation : "");
    fprintf(runtime->jsonl, ",\"model\":\"%s\",\"status\":\"%s\"}}\n",
            runtime->translator ? "apple" : "unavailable", status);
    flush_event(runtime);
    pthread_mutex_unlock(&runtime->artifact_lock);
}

static int transcribe_cb(void *context, const float *pcm, int count,
                         char *text, size_t text_cap,
                         char *language, size_t language_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !runtime->app->whistle || !runtime->app->whistle->loaded) return -1;
    pthread_mutex_lock(&runtime->app->live_lock);
    channel->epoch = runtime->translation_epoch;
    channel->translation_rc = 0;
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

static int translate_text(ascolto_live_runtime_t *runtime, const char *text,
                          const char *source_language, char *translated,
                          size_t translated_cap, char *error, size_t error_cap) {
    if (!runtime || !text) return -1;
    if (source_language && (!strncmp(source_language, "it", 2) || !strcmp(source_language, "it"))) {
        snprintf(translated, translated_cap, "%s", text);
        return 0;
    }
    if (runtime->test_translate)
        return runtime->test_translate(runtime->test_translate_context, text, source_language,
                                       translated, translated_cap, error, error_cap);
    if (!runtime->translator) {
        if (error && error_cap) snprintf(error, error_cap, "translator_unavailable");
        return -1;
    }
    int rc = ascolto_translation_translate(runtime->translator, text,
                                           source_language && source_language[0] ? source_language : "en",
                                           "it", translated, translated_cap, error, error_cap);
    return rc;
}

/* Adapter for the portable sentence loop used by the refinement path. */
static int translate_segment(void *context, const char *text, const char *source_language,
                             char *translated, size_t translated_cap,
                             char *error, size_t error_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel->runtime;
    pthread_mutex_lock(&runtime->app->live_lock);
    bool active = runtime->translate && runtime->translation_epoch == channel->epoch;
    pthread_mutex_unlock(&runtime->app->live_lock);
    if (!active) return -1;
    channel->translation_rc = translate_text(runtime, text, source_language, translated, translated_cap, error, error_cap);
    return channel->translation_rc;
}

static int translate_cb(void *context, const char *text, const char *source_language,
                        char *translated, size_t translated_cap,
                        char *error, size_t error_cap) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !text) return -1;
    /* With refinement active the draft is not translated: its text may still
       change, so the refinement thread translates the final text instead. */
    if (runtime->has_refiner) return -1;
    return translate_segment(channel, text, source_language, translated, translated_cap, error, error_cap);
}

static void translate_requests(ascolto_live_runtime_t *, ascolto_channel_t, const live_translation_request_t *, int);

static void caption_cb(void *context, double start_s, double end_s,
                       const char *source, const char *translated,
                       const char *language, bool translated_ok) {
    struct live_channel *channel = context;
    ascolto_live_runtime_t *runtime = channel ? channel->runtime : NULL;
    if (!runtime || !source || !source[0]) return;
    live_translation_request_t evicted = {0};
    uint32_t ordinal = write_caption(channel, start_s, end_s, source, translated,
                                     language, translated_ok, &evicted);
    if (evicted.ordinal) translate_requests(runtime, evicted.channel, &evicted, 1);
    if (ordinal) {
        ascolto_channel_t index = channel->mic ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS;
        schedule_refinement(runtime, index);
    }
}

/* Marks the channel dirty. Planning happens at dequeue, from the turns that
 * exist then, so a coalesced request still covers the audio it promised. */
static void schedule_refinement(ascolto_live_runtime_t *runtime, ascolto_channel_t channel) {
    if (!runtime->has_refiner || !runtime->refine_started) return;
    int index = channel_index(channel);
    pthread_mutex_lock(&runtime->refine_lock);
    runtime->dirty[index] = true;
    pthread_cond_signal(&runtime->refine_condition);
    pthread_mutex_unlock(&runtime->refine_lock);
}

/* Plans the next window at dequeue and finalises only attempted turns: a turn
 * that starts before this later window is done, an unattempted one never is. */
static bool plan_next_window(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                             ascolto_live_window_t *window, uint32_t *last_ordinal) {
    int index = channel_index(channel);
    pthread_mutex_lock(&runtime->app->live_lock);
    bool planned = ascolto_live_plan_catchup(
        &runtime->app->live_turns, channel, runtime->attempted_through[index],
        ASCOLTO_LIVE_REFINE_WINDOW_S, runtime->final_before_s[index], window, last_ordinal);
    if (planned) {
        if (window->start_s > runtime->final_before_s[index])
            runtime->final_before_s[index] = window->start_s;
        for (int position = 0; position < runtime->app->live_turns.count; position++) {
            ascolto_live_turn_t *turn = &runtime->app->live_turns.turns[position];
            if ((int)turn->channel == index &&
                turn->ordinal <= runtime->attempted_through[index] &&
                turn->start_s < window->start_s && !turn->settled) {
                turn->settled = true;
                runtime->app->live_turns.revision++;
            }
        }
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    if (planned) flush_markdown(runtime);
    return planned;
}

/* Stop drain: one last normal window ending at the newest turn, even when older
 * turns were never attempted. They are settled by the stop itself. */
static bool plan_stop_window(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                             ascolto_live_window_t *window, uint32_t *last_ordinal) {
    int index = channel_index(channel);
    pthread_mutex_lock(&runtime->app->live_lock);
    uint32_t newest = 0;
    for (int position = 0; position < runtime->app->live_turns.count; position++) {
        ascolto_live_turn_t *turn = &runtime->app->live_turns.turns[position];
        if ((int)turn->channel == index && turn->ordinal > newest) newest = turn->ordinal;
    }
    bool planned = newest && ascolto_live_plan_window(
        &runtime->app->live_turns, channel, newest, ASCOLTO_LIVE_REFINE_WINDOW_S,
        runtime->final_before_s[index], window);
    if (planned) {
        if (window->start_s > runtime->final_before_s[index])
            runtime->final_before_s[index] = window->start_s;
        *last_ordinal = newest;
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    return planned;
}

/* Coverage is by planned window, whatever the model returned: ok, empty and
 * failed all count as attempted. A catch-up backlog keeps the channel dirty,
 * except during the stop drain, which gets one last window and must exit. */
static void finish_attempt(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                           uint32_t last_ordinal, bool may_requeue) {
    int index = channel_index(channel);
    pthread_mutex_lock(&runtime->app->live_lock);
    if (last_ordinal > runtime->attempted_through[index])
        runtime->attempted_through[index] = last_ordinal;
    bool more = false;
    for (int position = 0; position < runtime->app->live_turns.count; position++) {
        const ascolto_live_turn_t *turn = &runtime->app->live_turns.turns[position];
        if ((int)turn->channel == index && turn->ordinal > runtime->attempted_through[index])
            more = true;
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    if (!more || !may_requeue) return;
    pthread_mutex_lock(&runtime->refine_lock);
    runtime->dirty[index] = true;
    pthread_mutex_unlock(&runtime->refine_lock);
}

static int add_translation_request(ascolto_live_turn_t *turn,
                                   live_translation_request_t *requests, int count) {
    if (!turn || turn->translation_state != ASCOLTO_LIVE_TRANSLATION_WAITING || !turn->text[0] ||
        count >= ASCOLTO_LIVE_TURNS_MAX)
        return count;
    live_translation_request_t *request = &requests[count];
    turn->translation_state = ASCOLTO_LIVE_TRANSLATION_IN_FLIGHT;
    request->epoch = turn->translation_epoch;
    request->ordinal = turn->ordinal;
    snprintf(request->text, sizeof(request->text), "%s", turn->text);
    snprintf(request->language, sizeof(request->language), "%s", turn->language);
    return count + 1;
}

/* Translates outside every lock, then stores each result only if the turn still
 * has the text that was sent. This runs before finish_attempt, so a turn is
 * never settled without its translation when the translator succeeded. */
static void translate_requests(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                               const live_translation_request_t *requests, int count) {
    for (int index = 0; index < count; index++) {
        char translated[4096] = {0};
        struct live_channel request = {.runtime = runtime, .epoch = requests[index].epoch};
        int rc = ascolto_live_translate_sentences(
            translate_segment, &request, requests[index].text,
            requests[index].language[0] ? requests[index].language : "auto",
            translated, sizeof(translated));
        pthread_mutex_lock(&runtime->app->live_lock);
        bool requested = runtime->translate && runtime->translation_epoch == request.epoch;
        bool ok = requested && rc == 0 && translated[0];
        ascolto_live_turn_t *turn = ascolto_live_turns_find(&runtime->app->live_turns, channel, requests[index].ordinal);
        bool matches = !turn || !strcmp(turn->text, requests[index].text);
        if (matches && turn) {
            turn->translation_state = requested ? ASCOLTO_LIVE_TRANSLATION_FINISHED : ASCOLTO_LIVE_TRANSLATION_OFF;
            runtime->app->live_turns.revision++;
            ascolto_live_turns_set_translation(&runtime->app->live_turns, channel,
                requests[index].ordinal, requests[index].text, translated, ok);
        }
        if (matches && requested) {
            if (ok) runtime->app->live_language_missing = false;
            else if (request.translation_rc == ASCOLTO_TRANSLATION_NOT_INSTALLED ||
                     request.translation_rc == ASCOLTO_TRANSLATION_UNSUPPORTED)
                runtime->app->live_language_missing = true;
        }
        pthread_mutex_unlock(&runtime->app->live_lock);
        if (matches)
            write_translated(runtime, channel, requests[index].ordinal, requests[index].text,
                             ok ? translated : "", !requested ? "not_requested" : ok ? "ok" : translation_status(request.translation_rc));
    }
}

/* Failed or empty refinement: translate the draft of every turn in the window
 * that still has no translation, once. */
static int collect_window_requests(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                                   const ascolto_live_window_t *window,
                                   live_translation_request_t *requests) {
    ascolto_live_turn_text_t assigned[ASCOLTO_LIVE_TURNS_MAX];
    int count = 0;
    pthread_mutex_lock(&runtime->app->live_lock);
    int assigned_count = ascolto_live_assign_words(&runtime->app->live_turns, channel, window,
                                                    NULL, 0, assigned, ASCOLTO_LIVE_TURNS_MAX);
    for (int index = 0; index < assigned_count; index++) {
        ascolto_live_turn_t *turn = ascolto_live_turns_find(&runtime->app->live_turns, channel,
                                                            assigned[index].ordinal);
        count = add_translation_request(turn, requests, count);
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    return count;
}

/* Decodes one window and hands its words back to the turns they belong to. The
 * model runs with no lock held, so live captions never wait on it. */
static void refine_window(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                          double start_s, double end_s) {
    int count = (int)((end_s - start_s) * ASCOLTO_SAMPLE_RATE + 0.5);
    float *pcm = count > 0 ? calloc((size_t)count, sizeof(float)) : NULL;
    int available = 0;
    if (pcm) {
        pthread_mutex_lock(&runtime->ring_lock);
        available = ascolto_live_ring_copy(runtime->ring[channel], start_s, end_s, pcm, count);
        pthread_mutex_unlock(&runtime->ring_lock);
    }
    const char *language = runtime->language[0] ? runtime->language : NULL;
    ascolto_stt_text_t text = {0};
    ascolto_stt_word_t words[ASCOLTO_LIVE_REFINE_WORDS_MAX];
    int word_count = 0;
    int rc = available == count && available > 0
        ? runtime->refiner.refine(runtime->refiner.ctx, pcm, count, start_s, language,
                                  runtime->keywords[0] ? runtime->keywords : NULL,
                                  &text, words, ASCOLTO_LIVE_REFINE_WORDS_MAX, &word_count)
        : -1;
    free(pcm);
    if (rc < 0 || !text.text[0]) {
        /* A failure is recorded, never shown: the draft stays readable and its
           translation falls back to that draft, once. */
        ascolto_live_window_t failed_window = {start_s, end_s};
        live_translation_request_t requests[ASCOLTO_LIVE_TURNS_MAX];
        int request_count = collect_window_requests(runtime, channel, &failed_window, requests);
        write_refined(runtime, channel, start_s, end_s, text.text, text.language,
                      rc < 0 ? "failed" : "empty", NULL, 0);
        translate_requests(runtime, channel, requests, request_count);
        return;
    }
    if (word_count < 0) word_count = 0;
    if (word_count > ASCOLTO_LIVE_REFINE_WORDS_MAX) word_count = ASCOLTO_LIVE_REFINE_WORDS_MAX;

    ascolto_live_window_t window = {start_s, end_s};
    ascolto_live_turn_text_t assigned[ASCOLTO_LIVE_TURNS_MAX];
    ascolto_live_turn_text_t replaced[ASCOLTO_LIVE_TURNS_MAX];
    live_translation_request_t requests[ASCOLTO_LIVE_TURNS_MAX];
    int replaced_count = 0, request_count = 0;
    pthread_mutex_lock(&runtime->app->live_lock);
    int assigned_count = ascolto_live_assign_words(&runtime->app->live_turns, channel, &window,
                                                    words, word_count, assigned,
                                                    ASCOLTO_LIVE_TURNS_MAX);
    for (int index = 0; index < assigned_count; index++) {
        ascolto_live_turn_t *turn = ascolto_live_turns_find(&runtime->app->live_turns, channel,
                                                            assigned[index].ordinal);
        /* Final while the window decoded: its text is settled, leave it alone.
           A turn without words keeps its draft instead of losing text. */
        if (!turn || turn->start_s < runtime->final_before_s[channel_index(channel)]) continue;
        if ((turn->state != ASCOLTO_LIVE_TURN_REFINED || strcmp(turn->text, assigned[index].text) != 0) &&
            ascolto_live_turns_replace(&runtime->app->live_turns, channel,
                                       assigned[index].ordinal, assigned[index].text))
            replaced[replaced_count++] = assigned[index];
        request_count = add_translation_request(turn, requests, request_count);
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
    write_refined(runtime, channel, start_s, end_s, text.text,
                  text.language[0] ? text.language : language, "ok", replaced, replaced_count);
    translate_requests(runtime, channel, requests, request_count);
}

/* Takes one dirty channel, alternating so a catch-up backlog cannot starve the
 * other. Once stopping, each still-dirty channel gets at most one last window. */
static bool take_channel(ascolto_live_runtime_t *runtime, ascolto_channel_t *channel,
                         bool *draining) {
    pthread_mutex_lock(&runtime->refine_lock);
    while (!runtime->refine_stopping &&
           (runtime->refine_stop_pending || (!runtime->dirty[0] && !runtime->dirty[1])))
        pthread_cond_wait(&runtime->refine_condition, &runtime->refine_lock);
    if (!runtime->dirty[0] && !runtime->dirty[1]) {
        pthread_mutex_unlock(&runtime->refine_lock);
        return false;
    }
    ascolto_channel_t preferred =
        runtime->next_channel == ASCOLTO_CHANNEL_MIC ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS;
    ascolto_channel_t other =
        preferred == ASCOLTO_CHANNEL_MIC ? ASCOLTO_CHANNEL_SYS : ASCOLTO_CHANNEL_MIC;
    ascolto_channel_t selected = runtime->dirty[channel_index(preferred)] ? preferred : other;
    runtime->dirty[channel_index(selected)] = false;
    runtime->next_channel = other;
    if (channel) *channel = selected;
    if (draining) *draining = runtime->refine_stopping;
    pthread_mutex_unlock(&runtime->refine_lock);
    return true;
}

/* One refinement thread per runtime, alternating channels so neither starves. */
static void *refine_main(void *argument) {
    ascolto_live_runtime_t *runtime = argument;
    for (;;) {
        ascolto_channel_t channel = ASCOLTO_CHANNEL_SYS;
        bool draining = false;
        if (!take_channel(runtime, &channel, &draining)) break;
        ascolto_live_window_t window = {0, 0};
        uint32_t last_ordinal = 0;
        bool planned = draining ? plan_stop_window(runtime, channel, &window, &last_ordinal)
                                : plan_next_window(runtime, channel, &window, &last_ordinal);
        if (!planned) continue;
        refine_window(runtime, channel, window.start_s, window.end_s);
        finish_attempt(runtime, channel, last_ordinal, !draining);
    }
    return NULL;
}

static void runtime_free(ascolto_live_runtime_t *runtime) {
    ascolto_echo_destroy(runtime->echo);
    ascolto_live_ring_destroy(runtime->ring[0]);
    ascolto_live_ring_destroy(runtime->ring[1]);
    pthread_cond_destroy(&runtime->refine_condition);
    pthread_mutex_destroy(&runtime->refine_lock);
    pthread_mutex_destroy(&runtime->artifact_lock);
    pthread_mutex_destroy(&runtime->ring_lock);
    free(runtime);
}

ascolto_live_runtime_t *ascolto_live_runtime_start(ascolto_live_app_t *app) {
    return ascolto_live_runtime_start_with_refiner(app, NULL);
}

ascolto_live_runtime_t *ascolto_live_runtime_start_with_refiner(
    ascolto_live_app_t *app, const ascolto_live_refiner_t *refiner) {
    if (!app || !app->files.md_path[0]) return NULL;
    ascolto_live_runtime_t *runtime = calloc(1, sizeof(*runtime));
    if (!runtime) return NULL;
    runtime->app = app;
    pthread_mutex_init(&runtime->ring_lock, NULL);
    pthread_mutex_init(&runtime->artifact_lock, NULL);
    pthread_mutex_init(&runtime->refine_lock, NULL);
    pthread_cond_init(&runtime->refine_condition, NULL);
    /* Without a model there is no thread, no history and no extra memory: the
       output is exactly the captions this runtime always produced. */
    if (refiner && refiner->refine) {
        runtime->refiner = *refiner;
        runtime->ring[ASCOLTO_CHANNEL_SYS] = ascolto_live_ring_create(
            (int64_t)(ASCOLTO_LIVE_RING_SECONDS * ASCOLTO_SAMPLE_RATE));
        runtime->ring[ASCOLTO_CHANNEL_MIC] = ascolto_live_ring_create(
            (int64_t)(ASCOLTO_LIVE_RING_SECONDS * ASCOLTO_SAMPLE_RATE));
        runtime->has_refiner = runtime->ring[ASCOLTO_CHANNEL_SYS] &&
                               runtime->ring[ASCOLTO_CHANNEL_MIC];
        if (!runtime->has_refiner) {
            ascolto_live_ring_destroy(runtime->ring[ASCOLTO_CHANNEL_SYS]);
            ascolto_live_ring_destroy(runtime->ring[ASCOLTO_CHANNEL_MIC]);
            runtime->ring[ASCOLTO_CHANNEL_SYS] = runtime->ring[ASCOLTO_CHANNEL_MIC] = NULL;
        }
    }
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
        runtime_free(runtime);
        return NULL;
    }
    *slash = '\0';
    snprintf(runtime->directory, sizeof(runtime->directory), "%s/Live-translation", parent);

    runtime->translate = app->config.live_translation;
    char helper[1024];
    if (ascolto_translation_default_helper(helper, sizeof(helper)) == 0)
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
        runtime_free(runtime);
        return NULL;
    }
    /* Without a canceller the microphone lane keeps its original audio. */
    runtime->echo = ascolto_echo_create();
    pthread_mutex_lock(&app->live_lock);
    app->live_active = true;
    app->live_language_missing = false;
    /* Turning translation off and on keeps the call's earlier turns: only a new
       session starts with an empty panel. */
    if (!app->live_turns.write_failed)
        snprintf(app->live_status, sizeof(app->live_status), "%s", !runtime->translate ? "Trascrizione live attiva" :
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
        runtime_free(runtime);
        return NULL;
    }
    if (runtime->has_refiner) {
        runtime->refine_started =
            pthread_create(&runtime->refine_thread, NULL, refine_main, runtime) == 0;
        /* A thread that cannot start turns refinement off: captions still flow. */
        runtime->has_refiner = runtime->refine_started;
    }
    return runtime;
}

void ascolto_live_runtime_set_translator_for_testing(ascolto_live_runtime_t *runtime,
    ascolto_live_translate_test_cb_t translate, void *context) {
    if (!runtime) return;
    runtime->test_translate = translate;
    runtime->test_translate_context = context;
}

/* Turns translation on or off for the open call without losing its captions. */
void ascolto_live_runtime_set_translation(ascolto_live_runtime_t *runtime, bool enabled) {
    if (!runtime) return;
    pthread_mutex_lock(&runtime->app->live_lock);
    if (runtime->translate != enabled) {
        runtime->translate = enabled;
        runtime->translation_epoch++;
        runtime->app->live_language_missing = false;
        if (!runtime->app->live_turns.write_failed)
            snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "%s",
                     enabled && runtime->translator ? "Traduzione live attiva" :
                     enabled ? "Motore di traduzione non disponibile" : "Trascrizione live attiva");
    }
    pthread_mutex_unlock(&runtime->app->live_lock);
}

const char *ascolto_live_runtime_keywords(const ascolto_live_runtime_t *runtime) {
    return runtime ? runtime->keywords : "";
}

static void feed_channel(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                         const float *samples, int count) {
    ascolto_live_worker_t *worker = NULL;
    if (count <= 0) return;
    worker = channel == ASCOLTO_CHANNEL_MIC ? runtime->mic_worker : runtime->worker;
    if (!worker) return;
    int index = channel_index(channel);
    /* The history records the chunk before the worker sees it, so a caption
       this chunk produces always finds its audio already stored. */
    if (runtime->has_refiner) {
        pthread_mutex_lock(&runtime->ring_lock);
        ascolto_live_ring_append(runtime->ring[index], samples, count, count);
        pthread_mutex_unlock(&runtime->ring_lock);
    }
    int accepted = ascolto_live_worker_feed(worker, samples, count);
    if (runtime->has_refiner && accepted < count) {
        /* Dropped input occupies its time as silence, like the live worker's
           gap, so ring time stays equal to caption time. */
        pthread_mutex_lock(&runtime->ring_lock);
        ascolto_live_ring_silence(runtime->ring[index], count - accepted);
        pthread_mutex_unlock(&runtime->ring_lock);
    }
    if (accepted < count) set_status(runtime, "Traduzione live · audio in ritardo");
}

/* Cancels speaker echo from one microphone block. The canceller delays its
   output by one block, so the lane stays a constant 20 ms behind; a block
   without its SYS pair uses silence as the reference. Returns the samples to
   feed, or -1 once the canceller fails and the original microphone is used. */
static int cancel_echo(ascolto_live_runtime_t *runtime, const float *mic, int count,
                       float output[ASCOLTO_FRAME_SAMPLES]) {
    static const float silence[ASCOLTO_FRAME_SAMPLES];
    const float *reference = runtime->echo_reference_count == count ? runtime->echo_reference
                                                                    : silence;
    runtime->echo_reference_count = 0;
    int produced = ascolto_echo_process(runtime->echo, mic, reference, count, output);
    if (produced < 0) {
        ascolto_echo_destroy(runtime->echo);
        runtime->echo = NULL;
    }
    return produced;
}

void ascolto_live_runtime_feed(ascolto_live_runtime_t *runtime, ascolto_channel_t channel,
                               const float *samples, int count) {
    if (!runtime || !samples || count <= 0) return;
    if (!runtime->echo) {
        feed_channel(runtime, channel, samples, count);
        return;
    }
    for (int offset = 0; offset < count; offset += ASCOLTO_FRAME_SAMPLES) {
        int block = count - offset;
        if (block > ASCOLTO_FRAME_SAMPLES) block = ASCOLTO_FRAME_SAMPLES;
        if (channel != ASCOLTO_CHANNEL_MIC) {
            memcpy(runtime->echo_reference, samples + offset, (size_t)block * sizeof(float));
            runtime->echo_reference_count = block;
            feed_channel(runtime, channel, samples + offset, block);
            continue;
        }
        float clean[ASCOLTO_FRAME_SAMPLES];
        int produced = runtime->echo ? cancel_echo(runtime, samples + offset, block, clean) : -1;
        if (produced >= 0) feed_channel(runtime, channel, clean, produced);
        else feed_channel(runtime, channel, samples + offset, block);
    }
}

void ascolto_live_runtime_stop(ascolto_live_runtime_t *runtime) {
    if (!runtime) return;
    /* Freeze new windows before the workers stop: their flush may add the last
       captions, and only the drain below may still decode after those. */
    if (runtime->refine_started) {
        pthread_mutex_lock(&runtime->refine_lock);
        runtime->refine_stop_pending = true;
        pthread_cond_signal(&runtime->refine_condition);
        pthread_mutex_unlock(&runtime->refine_lock);
    }
    /* The canceller still holds the last microphone block. */
    if (runtime->echo) {
        float tail[ASCOLTO_FRAME_SAMPLES];
        int produced = ascolto_echo_finish(runtime->echo, tail);
        if (produced > 0) feed_channel(runtime, ASCOLTO_CHANNEL_MIC, tail, produced);
    }
    ascolto_live_worker_stop(runtime->worker);
    ascolto_live_worker_destroy(runtime->worker);
    if (runtime->mic_worker) {
        ascolto_live_worker_stop(runtime->mic_worker);
        ascolto_live_worker_destroy(runtime->mic_worker);
    }
    /* The refinement thread finishes what is in flight, then runs at most one
       more window per still-dirty channel; only then are its artifacts freed. */
    if (runtime->refine_started) {
        pthread_mutex_lock(&runtime->refine_lock);
        runtime->refine_stopping = true;
        pthread_cond_signal(&runtime->refine_condition);
        pthread_mutex_unlock(&runtime->refine_lock);
        pthread_join(runtime->refine_thread, NULL);
        runtime->refine_started = false;
    }
    if (runtime->has_refiner) {
        for (int channel = 0; channel < 2; channel++) {
            live_translation_request_t remaining[ASCOLTO_LIVE_TURNS_MAX];
            int count = 0;
            pthread_mutex_lock(&runtime->app->live_lock);
            for (int i = 0; i < runtime->app->live_turns.count; ++i) {
                ascolto_live_turn_t *turn = &runtime->app->live_turns.turns[i];
                if ((int)turn->channel == channel)
                    count = add_translation_request(turn, remaining, count);
            }
            pthread_mutex_unlock(&runtime->app->live_lock);
            translate_requests(runtime, channel, remaining, count);
        }
    }
    pthread_mutex_lock(&runtime->app->live_lock);
    /* The call is over: no window can reach any turn again. */
    for (int position = 0; position < runtime->app->live_turns.count; position++)
        runtime->app->live_turns.turns[position].settled = true;
    runtime->app->live_active = false;
    runtime->app->live_language_missing = false;
    runtime->app->live_turns.revision++;
    if (!runtime->app->live_turns.write_failed)
        snprintf(runtime->app->live_status, sizeof(runtime->app->live_status), "Traduzione live terminata");
    pthread_mutex_unlock(&runtime->app->live_lock);
    flush_markdown(runtime);
    pthread_mutex_lock(&runtime->app->live_lock);
    bool writable = !runtime->app->live_turns.write_failed;
    pthread_mutex_unlock(&runtime->app->live_lock);
    if (runtime->jsonl && writable && !finalize_markdown(runtime)) write_failure(runtime);
    free(runtime->sys_channel);
    free(runtime->mic_channel);
    ascolto_translation_destroy(runtime->translator);
    if (runtime->jsonl) fclose(runtime->jsonl);
    if (runtime->md) fclose(runtime->md);
    runtime_free(runtime);
}
