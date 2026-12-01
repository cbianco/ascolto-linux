/* Real-time replay harness for the live transcript pipeline.
 *
 * Feeds two 16 kHz mono WAVs into the production live runtime, one channel each,
 * in 20 ms blocks paced on the wall clock divided by --speed (0 = as fast as
 * possible), then stops it. It measures how late each caption appears: the wall
 * time when the turn became visible through the app's live snapshot minus the
 * turn's end on the audio timeline.
 *
 * With --refine turbo the production Whisper large-v3-turbo refiner runs too, using
 * the installed model in the user's real config directory read-only.
 *
 * Usage:
 *   bin/ascolto-live-replay --mic MIC.wav --sys SYS.wav --out DIR
 *                           [--speed 1.0] [--language it] [--keywords "a,b"]
 *                           [--refine turbo] [--models-config PATH] [--translate]
 */
#include "ascolto.h"
#include "ascolto/filesystem.h"
#include "ascolto/offline.h"
#include "live_refiner.h"

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define BLOCK_SAMPLES 320 /* 20 ms at 16 kHz */
#define POLL_INTERVAL_NS 100000000L /* 100 ms */

typedef struct {
    int channel; /* ASCOLTO_CHANNEL_* */
    uint32_t ordinal;
    double end_s; /* caption end on the audio timeline */
    double wall_s; /* first poll that saw it, on the same replay origin */
} caption_sample_t;

typedef struct {
    ascolto_live_app_t *app;
    pthread_t thread;
    pthread_mutex_t lock;
    atomic_int stop;
    double origin_s; /* wall time of audio timeline zero */
    uint32_t seen[2];
    caption_sample_t *samples;
    size_t count;
    size_t capacity;
} replay_poller_t;

static double monotonic_s(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

static void sleep_until(double target_s) {
    for (;;) {
        double remaining = target_s - monotonic_s();
        if (remaining <= 0.0) return;
        struct timespec request;
        request.tv_sec = (time_t)remaining;
        request.tv_nsec = (long)((remaining - (double)request.tv_sec) * 1e9);
        if (nanosleep(&request, NULL) == 0 || errno != EINTR) return;
    }
}

static void poller_record(replay_poller_t *poller, int channel, uint32_t ordinal,
                          double end_s, double wall_s) {
    if (poller->count == poller->capacity) {
        size_t capacity = poller->capacity ? poller->capacity * 2 : 64;
        caption_sample_t *grown = realloc(poller->samples, capacity * sizeof(*grown));
        if (!grown) return;
        poller->samples = grown;
        poller->capacity = capacity;
    }
    caption_sample_t *sample = &poller->samples[poller->count++];
    sample->channel = channel;
    sample->ordinal = ordinal;
    sample->end_s = end_s;
    sample->wall_s = wall_s;
}

/* The snapshot is a full copy under the live lock, so polling never blocks the
   workers and never reads a half-written turn. */
static void poll_once(replay_poller_t *poller) {
    ascolto_live_turns_t turns = {0};
    ascolto_live_app_copy_live_state(poller->app, &turns, NULL, 0, NULL, NULL);
    double wall_s = monotonic_s() - poller->origin_s;
    pthread_mutex_lock(&poller->lock);
    for (int index = 0; index < turns.count; index++) {
        const ascolto_live_turn_t *turn = &turns.turns[index];
        int channel = turn->channel == ASCOLTO_CHANNEL_MIC ? ASCOLTO_CHANNEL_MIC
                                                          : ASCOLTO_CHANNEL_SYS;
        int slot = channel == ASCOLTO_CHANNEL_MIC ? 0 : 1;
        if (turn->ordinal <= poller->seen[slot]) continue;
        poller->seen[slot] = turn->ordinal;
        poller_record(poller, channel, turn->ordinal, turn->end_s, wall_s);
    }
    pthread_mutex_unlock(&poller->lock);
}

static void *poller_main(void *context) {
    replay_poller_t *poller = context;
    while (!atomic_load(&poller->stop)) {
        poll_once(poller);
        struct timespec request = {0, POLL_INTERVAL_NS};
        nanosleep(&request, NULL);
    }
    return NULL;
}

static int wav_load_channel(const char *label, const char *path, ascolto_audio_buffer_t *audio) {
    int rc = ascolto_wav_load(path, audio);
    if (rc != 0) {
        fprintf(stderr, "error: cannot load the %s WAV %s (ascolto_wav_load=%d)\n",
                label, path, rc);
        return -1;
    }
    if (audio->sample_rate != ASCOLTO_SAMPLE_RATE) {
        fprintf(stderr, "error: the %s WAV is %d Hz; replay needs 16 kHz mono\n",
                label, audio->sample_rate);
        return -1;
    }
    if (audio->num_samples <= 0) {
        fprintf(stderr, "error: the %s WAV has no samples\n", label);
        return -1;
    }
    return 0;
}

/* --keywords takes a comma-separated list; Whistle wants one term per line. */
static void keywords_from_list(const char *list, char *out, size_t cap) {
    out[0] = '\0';
    if (!list) return;
    size_t used = 0;
    const char *cursor = list;
    while (*cursor) {
        while (*cursor == ',' || *cursor == ' ' || *cursor == '\t') cursor++;
        const char *start = cursor;
        while (*cursor && *cursor != ',') cursor++;
        const char *end = cursor;
        while (end > start && (end[-1] == ' ' || end[-1] == '\t')) end--;
        if (end > start && used + 2 < cap) {
            if (used) out[used++] = '\n';
            size_t length = (size_t)(end - start);
            if (length > cap - used - 1) length = cap - used - 1;
            memcpy(out + used, start, length);
            used += length;
            out[used] = '\0';
        }
    }
}

static double percentile(const double *values, size_t count, double percentage) {
    if (!count) return 0.0;
    double position = (double)(count - 1) * percentage / 100.0;
    size_t lower = (size_t)position;
    size_t upper = lower + 1 < count ? lower + 1 : count - 1;
    return values[lower] + (values[upper] - values[lower]) * (position - (double)lower);
}

static int compare_doubles(const void *left, const void *right) {
    double a = *(const double *)left, b = *(const double *)right;
    return (a > b) - (a < b);
}

/* Wraps the injected refiner so the replay can report per-window latency. The
 * callback runs only on the refinement thread; the summary reads after stop. */
typedef struct {
    const ascolto_live_refiner_t *inner;
    double *latencies_s;
    size_t count;
    size_t capacity;
} replay_refiner_t;

static void replay_record_latency(replay_refiner_t *wrapper, double elapsed_s) {
    if (wrapper->count == wrapper->capacity) {
        size_t capacity = wrapper->capacity ? wrapper->capacity * 2 : 32;
        double *grown = realloc(wrapper->latencies_s, capacity * sizeof(*grown));
        if (!grown) return;
        wrapper->latencies_s = grown;
        wrapper->capacity = capacity;
    }
    wrapper->latencies_s[wrapper->count++] = elapsed_s;
}

static int replay_refine(void *context, const float *pcm, int count, double window_start_s,
                         const char *language, const char *prompt, ascolto_stt_text_t *out,
                         ascolto_stt_word_t *words, int words_cap, int *word_count) {
    replay_refiner_t *wrapper = context;
    double started = monotonic_s();
    int rc = wrapper->inner->refine(wrapper->inner->ctx, pcm, count, window_start_s, language,
                                    prompt, out, words, words_cap, word_count);
    replay_record_latency(wrapper, monotonic_s() - started);
    return rc;
}

/* One block of a channel, zero-padded past the end of its audio. */
static void fill_block(float *block, int count, const ascolto_audio_buffer_t *audio, int position) {
    memset(block, 0, (size_t)count * sizeof(float));
    int available = audio->num_samples - position;
    if (available <= 0) return;
    if (available > count) available = count;
    memcpy(block, audio->samples + position, (size_t)available * sizeof(float));
}

static void usage(void) {
    fprintf(stderr,
            "usage: ascolto-live-replay --mic MIC.wav --sys SYS.wav --out DIR\n"
            "                           [--speed 1.0] [--language it] [--keywords \"a,b\"]\n"
            "                           [--refine turbo] [--models-config PATH] [--translate]\n");
}

int main(int argc, char **argv) {
    const char *mic_path = NULL, *sys_path = NULL, *out_dir = NULL;
    const char *language = "it", *keyword_list = NULL;
    const char *models_config = NULL;
    bool refine_turbo = false, translate = false;
    double speed = 1.0;
    for (int index = 1; index < argc; index++) {
        const char *arg = argv[index];
        const char *value = index + 1 < argc ? argv[index + 1] : NULL;
        if (!strcmp(arg, "--mic") && value) { mic_path = value; index++; }
        else if (!strcmp(arg, "--sys") && value) { sys_path = value; index++; }
        else if (!strcmp(arg, "--out") && value) { out_dir = value; index++; }
        else if (!strcmp(arg, "--language") && value) { language = value; index++; }
        else if (!strcmp(arg, "--keywords") && value) { keyword_list = value; index++; }
        else if (!strcmp(arg, "--refine") && value) {
            if (!strcmp(value, "turbo")) refine_turbo = true;
            else if (!strcmp(value, "none")) refine_turbo = false;
            else {
                fprintf(stderr, "error: --refine accepts only turbo or none\n");
                return 2;
            }
            index++;
        }
        else if (!strcmp(arg, "--models-config") && value) { models_config = value; index++; }
        else if (!strcmp(arg, "--translate")) { translate = true; }
        else if (!strcmp(arg, "--speed") && value) {
            char *end = NULL;
            speed = strtod(value, &end);
            if (!end || *end || !(speed >= 0.0) || !isfinite(speed)) {
                fprintf(stderr, "error: --speed needs a non-negative number\n");
                return 2;
            }
            index++;
        } else {
            usage();
            return 2;
        }
    }
    if (!mic_path || !sys_path || !out_dir) {
        usage();
        return 2;
    }
    if (ascolto_mkdir_p(out_dir) != 0) {
        fprintf(stderr, "error: cannot create the output directory %s\n", out_dir);
        return 1;
    }

    ascolto_audio_buffer_t mic = {0}, sys = {0};
    if (wav_load_channel("microphone", mic_path, &mic)) return 1;
    if (wav_load_channel("system", sys_path, &sys)) return 1;
    int total_samples = mic.num_samples > sys.num_samples ? mic.num_samples : sys.num_samples;

    ascolto_whistle_t whistle = {0};
    if (ascolto_whistle_init(&whistle, "models/whistle.cact") != 0 || !whistle.loaded) {
        fprintf(stderr, "error: cannot load models/whistle.cact\n");
        return 1;
    }

    /* Same wiring as tests/live_runtime.c: a private config and database, so the
       replay never touches the user's settings, keywords or archive. */
    ascolto_config_t config;
    ascolto_config_init_defaults(&config);
    snprintf(config.config_path, sizeof(config.config_path), "%s/config.json", out_dir);
    snprintf(config.output_dir, sizeof(config.output_dir), "%s", out_dir);
    snprintf(config.language, sizeof(config.language), "%s", language);
    /* Captions carry the source text; translation is opt-in for this replay. */
    config.live_translation = translate;
    if (ascolto_config_save(&config, NULL) != 0) {
        fprintf(stderr, "error: cannot save the replay config in %s\n", out_dir);
        return 1;
    }
    char keywords[2048];
    keywords_from_list(keyword_list, keywords, sizeof(keywords));
    if (keywords[0]) {
        ascolto_db_t *database = NULL;
        if (ascolto_storage_open(config.config_path, &database) != 0 || !database) {
            fprintf(stderr, "error: cannot open the replay database\n");
            return 1;
        }
        int rc = ascolto_storage_set_keywords(database, keywords);
        ascolto_db_close(database);
        if (rc != 0) {
            fprintf(stderr, "error: cannot store the replay keywords\n");
            return 1;
        }
    }

    ascolto_live_app_t app = {0};
    pthread_mutex_init(&app.asr_lock, NULL);
    pthread_mutex_init(&app.live_lock, NULL);
    app.whistle = &whistle;
    app.config = config;
    snprintf(app.files.md_path, sizeof(app.files.md_path), "%s/transcript.md", out_dir);

    ascolto_local_models_t *models = NULL;
    ascolto_live_refiner_context_t *refiner_context = NULL;
    replay_refiner_t refiner_wrapper = {0};
    ascolto_live_runtime_t *runtime = NULL;
    if (refine_turbo) {
        char default_config[1024];
        if (!models_config) {
            const char *home = getenv("HOME");
            if (!home || !home[0]) {
                fprintf(stderr, "error: HOME is not set; pass --models-config PATH\n");
                return 1;
            }
            snprintf(default_config, sizeof(default_config),
                     "%s/.config/ascolto/config.json", home);
            models_config = default_config;
        }
        models = ascolto_local_models_create(models_config);
        if (!models) {
            fprintf(stderr, "error: cannot open the model manager for %s\n", models_config);
            return 1;
        }
        ascolto_local_models_snapshot_t snapshot = {0};
        for (int attempt = 0; attempt < 6000; attempt++) {
            ascolto_local_models_snapshot(models, &snapshot);
            bool scanning = false;
            for (int index = 1; index < ASCOLTO_LOCAL_MODEL_COUNT; index++)
                if (snapshot.models[index].state == ASCOLTO_MODEL_CHECKING ||
                    snapshot.models[index].state == ASCOLTO_MODEL_VERIFYING)
                    scanning = true;
            if (!scanning) break;
            struct timespec wait = {0, 10000000};
            nanosleep(&wait, NULL);
        }
        bool ready = false;
        for (int index = 0; index < ASCOLTO_LOCAL_MODEL_COUNT; index++)
            if (!strcmp(snapshot.models[index].id, ASCOLTO_LIVE_REFINER_MODEL) &&
                snapshot.models[index].state == ASCOLTO_MODEL_READY)
                ready = true;
        if (!ready) {
            fprintf(stderr,
                    "error: %s is not installed and verified in %s; install it before --refine turbo\n",
                    ASCOLTO_LIVE_REFINER_MODEL, models_config);
            ascolto_local_models_destroy(models);
            return 1;
        }
        refiner_context = ascolto_live_refiner_create(models);
        const ascolto_live_refiner_t *inner = ascolto_live_refiner_interface(refiner_context);
        if (!inner) {
            fprintf(stderr, "error: cannot create the turbo refiner\n");
            ascolto_live_refiner_destroy(refiner_context);
            ascolto_local_models_destroy(models);
            return 1;
        }
        refiner_wrapper.inner = inner;
        ascolto_live_refiner_t wrapper = { replay_refine, &refiner_wrapper, inner->model };
        runtime = ascolto_live_runtime_start_with_refiner(&app, &wrapper);
    } else {
        runtime = ascolto_live_runtime_start(&app);
    }
    if (!runtime) {
        fprintf(stderr, "error: the live runtime did not start\n");
        ascolto_live_refiner_destroy(refiner_context);
        ascolto_local_models_destroy(models);
        return 1;
    }

    replay_poller_t poller = {0};
    pthread_mutex_init(&poller.lock, NULL);
    poller.app = &app;
    poller.origin_s = monotonic_s();
    atomic_init(&poller.stop, 0);
    pthread_create(&poller.thread, NULL, poller_main, &poller);

    float mic_block[BLOCK_SAMPLES], sys_block[BLOCK_SAMPLES];
    for (int position = 0; position < total_samples; position += BLOCK_SAMPLES) {
        int count = total_samples - position;
        if (count > BLOCK_SAMPLES) count = BLOCK_SAMPLES;
        /* A channel that runs short feeds silence: both channels keep the same
           timeline, as the capture path does for missing audio. */
        fill_block(mic_block, count, &mic, position);
        fill_block(sys_block, count, &sys, position);
        ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_MIC, mic_block, count);
        ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_SYS, sys_block, count);
        if (speed > 0.0) {
            double audio_s = (double)(position + count) / (double)ASCOLTO_SAMPLE_RATE;
            sleep_until(poller.origin_s + audio_s / speed);
        }
    }
    double wall_s = monotonic_s() - poller.origin_s;
    ascolto_live_runtime_stop(runtime);
    double stop_wall_s = monotonic_s() - poller.origin_s;
    /* The runtime joined its refinement thread; only now are its model and
       private session safe to close, before the manager itself. */
    ascolto_live_refiner_destroy(refiner_context);
    ascolto_local_models_destroy(models);

    /* Captions flushed while stopping belong to this call: one last look after the
       runtime has drained, then the poller can quit. */
    poll_once(&poller);
    atomic_store(&poller.stop, 1);
    pthread_join(poller.thread, NULL);

    char jsonl_path[1024];
    snprintf(jsonl_path, sizeof(jsonl_path), "%s/Live-translation/live-translation.jsonl", out_dir);
    int captions = 0, per_channel[2] = {0, 0};
    int refined_events = 0, refined_ok = 0, refined_empty = 0, refined_failed = 0;
    double newest_draft_end = 0, latest_refined_end = -1, max_backlog = 0;
    FILE *jsonl = fopen(jsonl_path, "rb");
    if (jsonl) {
        char line[8192];
        while (fgets(line, sizeof(line), jsonl)) {
            if (strstr(line, "\"event\":\"live_translation\"")) {
                captions++;
                if (strstr(line, "\"channel\":\"MIC\"")) per_channel[0]++;
                else if (strstr(line, "\"channel\":\"SYS\"")) per_channel[1]++;
                const char *end = strstr(line, "\"end_s\":");
                if (end) {
                    double value = strtod(end + strlen("\"end_s\":"), NULL);
                    if (value > newest_draft_end) newest_draft_end = value;
                }
            } else if (strstr(line, "\"event\":\"refined\"")) {
                refined_events++;
                if (strstr(line, "\"status\":\"ok\"")) refined_ok++;
                else if (strstr(line, "\"status\":\"empty\"")) refined_empty++;
                else if (strstr(line, "\"status\":\"failed\"")) refined_failed++;
                const char *end = strstr(line, "\"window_end_s\":");
                if (end) {
                    double value = strtod(end + strlen("\"window_end_s\":"), NULL);
                    latest_refined_end = value;
                    double backlog = newest_draft_end - value;
                    if (backlog > max_backlog) max_backlog = backlog;
                }
            }
        }
        fclose(jsonl);
    }
    if (latest_refined_end >= 0 && newest_draft_end > latest_refined_end) {
        double backlog = newest_draft_end - latest_refined_end;
        if (backlog > max_backlog) max_backlog = backlog;
    }

    size_t sample_count;
    pthread_mutex_lock(&poller.lock);
    sample_count = poller.count;
    double *delays = sample_count ? calloc(sample_count, sizeof(double)) : NULL;
    for (size_t index = 0; delays && index < sample_count; index++)
        delays[index] = poller.samples[index].wall_s - poller.samples[index].end_s;
    pthread_mutex_unlock(&poller.lock);

    printf("audio_s=%.3f\n", (double)total_samples / (double)ASCOLTO_SAMPLE_RATE);
    printf("wall_s=%.3f (feed %.3f + drain %.3f)\n", stop_wall_s, wall_s, stop_wall_s - wall_s);
    if (speed > 0.0) printf("speed=%.2f\n", speed);
    else printf("speed=0 (as fast as possible)\n");
    printf("captions=%d (MIC %d, SYS %d)\n", captions, per_channel[0], per_channel[1]);
    if (sample_count && delays) {
        qsort(delays, sample_count, sizeof(double), compare_doubles);
        double sum = 0.0;
        for (size_t index = 0; index < sample_count; index++) sum += delays[index];
        printf("delay_s mean=%.3f p50=%.3f p95=%.3f max=%.3f (n=%zu)\n",
               sum / (double)sample_count, percentile(delays, sample_count, 50),
               percentile(delays, sample_count, 95), delays[sample_count - 1], sample_count);
    } else {
        printf("delay_s unavailable (no turn was observed)\n");
    }
    if (refine_turbo) {
        printf("refined_events=%d (ok=%d, empty=%d, failed=%d)\n",
               refined_events, refined_ok, refined_empty, refined_failed);
        if (refiner_wrapper.count) {
            qsort(refiner_wrapper.latencies_s, refiner_wrapper.count, sizeof(double),
                  compare_doubles);
            double sum = 0.0;
            for (size_t index = 0; index < refiner_wrapper.count; index++)
                sum += refiner_wrapper.latencies_s[index];
            printf("refine_s mean=%.3f p50=%.3f p95=%.3f max=%.3f (n=%zu)\n",
                   sum / (double)refiner_wrapper.count,
                   percentile(refiner_wrapper.latencies_s, refiner_wrapper.count, 50),
                   percentile(refiner_wrapper.latencies_s, refiner_wrapper.count, 95),
                   refiner_wrapper.latencies_s[refiner_wrapper.count - 1],
                   refiner_wrapper.count);
        } else {
            printf("refine_s unavailable (no refinement call)\n");
        }
        printf("refine_backlog_s max=%.3f\n", max_backlog);
    }
    printf("jsonl=%s\n", jsonl_path);

    free(refiner_wrapper.latencies_s);
    free(delays);
    free(poller.samples);
    pthread_mutex_destroy(&poller.lock);
    ascolto_audio_free(&mic);
    ascolto_audio_free(&sys);
    ascolto_whistle_free(&whistle);
    pthread_mutex_destroy(&app.asr_lock);
    pthread_mutex_destroy(&app.live_lock);
    if (!jsonl || captions == 0) {
        fprintf(stderr, "error: the replay produced no caption event\n");
        return 1;
    }
    return 0;
}
