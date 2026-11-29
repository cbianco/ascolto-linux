#include "ascolto.h"
#include "ascolto/live_translation.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t condition;
    bool entered;
    bool release;
    int calls;
    uint64_t generation;
    ascolto_live_app_t* app;
    _Atomic bool manual_done;
} controlled_drain_t;

/* Replace only the hardware drain in this binary. All session transitions and
   PCM/VAD processing are production code; no real microphone is opened. */
void ascolto_macos_capture_finish_session(ascolto_macos_capture_t* capture, uint64_t generation) {
    if (!capture) return;
    controlled_drain_t* drain = (controlled_drain_t*)capture;
    pthread_mutex_lock(&drain->lock);
    drain->calls++;
    drain->generation = generation;
    drain->entered = true;
    pthread_cond_broadcast(&drain->condition);
    while (!drain->release) pthread_cond_wait(&drain->condition, &drain->lock);
    pthread_mutex_unlock(&drain->lock);
}

static double now_s(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec + time.tv_nsec / 1e9;
}

static int init_app(ascolto_live_app_t* app, const char* directory, const char* name) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s.json", directory, name);
    ascolto_config_t config;
    ascolto_config_init_defaults(&config);
    config.auto_trigger_mic = false;
    config.save_audio = false;
    snprintf(config.output_dir, sizeof(config.output_dir), "%s", directory);
    if (ascolto_config_save(&config, path) != 0) return 1;
    return ascolto_live_app_init(app, NULL, path);
}

static void* hold_processing_lock(void* argument) {
    controlled_drain_t* context = argument;
    pthread_mutex_lock(&context->app->lock);
    pthread_mutex_lock(&context->lock);
    context->entered = true;
    pthread_cond_broadcast(&context->condition);
    pthread_mutex_unlock(&context->lock);
    usleep(1500000); /* Model a long ASR call holding the processing mutex. */
    pthread_mutex_unlock(&context->app->lock);
    return NULL;
}

static void wait_entered(controlled_drain_t* context) {
    pthread_mutex_lock(&context->lock);
    while (!context->entered) pthread_cond_wait(&context->condition, &context->lock);
    pthread_mutex_unlock(&context->lock);
}

static void init_context(controlled_drain_t* context, ascolto_live_app_t* app) {
    memset(context, 0, sizeof(*context));
    pthread_mutex_init(&context->lock, NULL);
    pthread_cond_init(&context->condition, NULL);
    context->app = app;
    atomic_init(&context->manual_done, false);
}

static void free_context(controlled_drain_t* context) {
    pthread_mutex_destroy(&context->lock);
    pthread_cond_destroy(&context->condition);
}

static int verify_ui_snapshot(const char* directory) {
    ascolto_live_app_t app;
    if (init_app(&app, directory, "ui-snapshot")) return 1;
    ascolto_live_app_start_session(&app, true);
    controlled_drain_t context;
    init_context(&context, &app);
    pthread_t holder;
    pthread_create(&holder, NULL, hold_processing_lock, &context);
    wait_entered(&context);
    double start = now_s();
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(&app, &snapshot);
    char status[64];
    ascolto_live_app_format_statusbar(&app, status, sizeof(status));
    double elapsed_ms = (now_s() - start) * 1000.0;
    bool pass = snapshot.state == ASCOLTO_STATE_RECORDING && elapsed_ms < 100.0;
    pthread_join(holder, NULL);
    ascolto_live_app_free(&app);
    free_context(&context);
    printf("[%s] UI snapshot/status read during blocked ASR: %.2f ms\n", pass ? "PASS" : "FAIL", elapsed_ms);
    return pass ? 0 : 1;
}

static void* automatic_stop(void* argument) {
    controlled_drain_t* context = argument;
    ascolto_live_app_on_mic_hardware_change(context->app, false, "Test microphone");
    return NULL;
}

static void* manual_stop(void* argument) {
    controlled_drain_t* context = argument;
    ascolto_live_app_stop_session(context->app);
    context->manual_done = true;
    return NULL;
}

static int verify_committed_stop(const char* directory, bool pause) {
    ascolto_live_app_t app;
    if (init_app(&app, directory, pause ? "pause-drain" : "auto-drain")) return 1;
    controlled_drain_t context;
    init_context(&context, &app);
    pthread_mutex_lock(&app.lock);
    app.mic_hardware_active = false;
    app.capture = (ascolto_macos_capture_t*)&context;
    pthread_mutex_unlock(&app.lock);
    ascolto_live_app_set_auto_trigger(&app, true);
    ascolto_live_app_on_mic_hardware_change(&app, true, "Test microphone");
    pthread_t monitor, manual;
    pthread_create(&monitor, NULL, automatic_stop, &context);
    wait_entered(&context);
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(&app, &snapshot);
    bool stopping = snapshot.state == ASCOLTO_STATE_STOPPING;
    int start_result = ascolto_live_app_start_session(&app, true);
    if (pause) ascolto_live_app_set_paused(&app, true);
    else ascolto_live_app_set_auto_trigger(&app, false);
    pthread_create(&manual, NULL, manual_stop, &context);
    usleep(20000);
    bool duplicate_waits = !context.manual_done;
    pthread_mutex_lock(&context.lock);
    context.release = true;
    pthread_cond_broadcast(&context.condition);
    pthread_mutex_unlock(&context.lock);
    pthread_join(monitor, NULL);
    pthread_join(manual, NULL);
    ascolto_live_app_read_snapshot(&app, &snapshot);
    bool pass = stopping && start_result == -2 && duplicate_waits && context.calls == 1 &&
                snapshot.state == ASCOLTO_STATE_IDLE && !snapshot.session_paused &&
                app.session_generation == context.generation;
    pthread_mutex_lock(&app.lock);
    app.capture = NULL;
    pthread_mutex_unlock(&app.lock);
    ascolto_live_app_free(&app);
    free_context(&context);
    printf("[%s] Committed stop survives %s during drain; duplicate stop drains once\n",
           pass ? "PASS" : "FAIL", pause ? "pause" : "auto-trigger disabled");
    return pass ? 0 : 1;
}

typedef struct {
    int count;
    double starts[4];
    double ends[4];
} turns_t;
static void save_turn(ascolto_channel_t channel, const float* pcm, int count,
                      double start, double end, float rms, void* userdata) {
    (void)channel; (void)pcm; (void)count; (void)rms;
    turns_t* turns = userdata;
    if (turns->count < 4) {
        turns->starts[turns->count] = start;
        turns->ends[turns->count] = end;
    }
    turns->count++;
}

static void drain_pcm(ascolto_capture_buffer_t* buffer, ascolto_live_app_t* app,
                       ascolto_audio_chunker_t* vad, turns_t* turns) {
    float mic[320], sys[320];
    int count;
    while ((count = ascolto_capture_buffer_pop(buffer, mic, sys, 320, false)) > 0) {
        ascolto_live_app_feed_audio(app, ASCOLTO_CHANNEL_SYS, sys, count);
        ascolto_live_app_feed_audio(app, ASCOLTO_CHANNEL_MIC, mic, count);
        ascolto_audio_chunker_feed(vad, sys, count, save_turn, turns);
    }
}

static int verify_overflow_time(const char* directory) {
    ascolto_live_app_t app;
    if (init_app(&app, directory, "overflow")) return 1;
    ascolto_live_app_start_session(&app, true);
    app.files.mic_raw = tmpfile();
    app.files.sys_raw = tmpfile();
    ascolto_capture_buffer_t* buffer = ascolto_capture_buffer_create(6400);
    ascolto_audio_chunker_t vad;
    ascolto_audio_chunker_init(&vad, ASCOLTO_CHANNEL_SYS);
    turns_t turns = {0};
    float speech[3200], silence[3200] = {0};
    for (int i = 0; i < 3200; i++) speech[i] = 0.1f * sinf(2.0f * 3.14159265f * i / 80.0f);
    int64_t cursor = 0;
    for (int i = 0; i < 2; i++, cursor += 3200) {
        ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, speech, 3200, cursor);
        ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, silence, 3200, cursor);
        drain_pcm(buffer, &app, &vad, &turns);
    }
    /* Pause the consumer while 3s of speech enters a 0.4s queue: the 2.6s gap
       must appear in both archived raw channels and reach the model unchanged. */
    for (int i = 0; i < 15; i++, cursor += 3200) {
        ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, speech, 3200, cursor);
        ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, silence, 3200, cursor);
    }
    drain_pcm(buffer, &app, &vad, &turns);
    for (int i = 0; i < 2; i++, cursor += 3200) {
        ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, silence, 3200, cursor);
        ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, silence, 3200, cursor);
        drain_pcm(buffer, &app, &vad, &turns);
    }
    ascolto_audio_chunker_flush(&vad, save_turn, &turns);
    bool pass = ascolto_capture_buffer_dropped(buffer) == 41600 &&
                vad.total_samples_processed == cursor && app.sys_chunks.total_samples_processed == cursor &&
                app.mic_chunks.total_samples_processed == cursor && turns.count == 1 &&
                turns.starts[0] == 0 && fabs(turns.ends[0] - (double)cursor / ASCOLTO_SAMPLE_RATE) < .001 &&
                app.files.mic_raw && app.files.sys_raw &&
                ftell(app.files.mic_raw) == cursor * (int64_t)sizeof(float) &&
                ftell(app.files.sys_raw) == cursor * (int64_t)sizeof(float);
    float sample = 1;
    if (app.files.sys_raw) {
        fseek(app.files.sys_raw, 16000 * (long)sizeof(float), SEEK_SET);
        if (fread(&sample, sizeof(sample), 1, app.files.sys_raw) != 1 || sample != 0) pass = false;
        fseek(app.files.sys_raw, 0, SEEK_END);
    }
    printf("[%s] Overflow preserves %.2fs, raw stereo length and complete model input\n",
           pass ? "PASS" : "FAIL", (double)cursor / ASCOLTO_SAMPLE_RATE);
    ascolto_audio_chunker_free(&vad);
    ascolto_capture_buffer_free(buffer);
    ascolto_live_app_free(&app);
    return pass ? 0 : 1;
}

/* Pause is a property of the capture timeline, not of the moment a sample
   drains. Audio queued while paused must come back as silence on both channels
   even when the consumer only catches up after a resume or a stop. */
static ascolto_capture_buffer_t* hook_buffer;
static int hook_calls;

static void pause_hook(void* context, bool paused) {
    (void)context;
    hook_calls++;
    ascolto_capture_buffer_set_paused(hook_buffer, paused);
}

/* Pops everything, feeding the controller exactly as the capture worker does. */
static int64_t drain_all(ascolto_capture_buffer_t* buffer, ascolto_live_app_t* app) {
    float mic[320], sys[320];
    int count;
    int64_t total = 0;
    while ((count = ascolto_capture_buffer_pop(buffer, mic, sys, 320, true)) > 0) {
        ascolto_live_app_feed_audio(app, ASCOLTO_CHANNEL_SYS, sys, count);
        ascolto_live_app_feed_audio(app, ASCOLTO_CHANNEL_MIC, mic, count);
        total += count;
    }
    return total;
}

static bool raw_matches(FILE* file, int64_t start, int count, float value) {
    if (!file) return false;
    for (int64_t i = 0; i < count; i++) {
        float sample = 0;
        if (fseek(file, (long)((start + i) * (int64_t)sizeof(float)), SEEK_SET) != 0) return false;
        if (fread(&sample, sizeof(sample), 1, file) != 1) return false;
        if (fabsf(sample - value) > 1e-6f) return false;
    }
    return true;
}

static int verify_pause_timeline(const char* directory) {
    ascolto_live_app_t app;
    if (init_app(&app, directory, "pause-timeline")) return 1;
    ascolto_capture_buffer_t* buffer = ascolto_capture_buffer_create(320 * 1024);
    if (!buffer) { ascolto_live_app_free(&app); return 1; }
    hook_buffer = buffer;
    hook_calls = 0;
    pthread_mutex_lock(&app.lock);
    app.capture_pause_hook = pause_hook; /* Production wiring, without Core Audio. */
    pthread_mutex_unlock(&app.lock);
    ascolto_live_app_start_session(&app, true);
    app.files.mic_raw = tmpfile();
    app.files.sys_raw = tmpfile();

    float before[3200], during[3200], after[3200], late[1600];
    for (int i = 0; i < 3200; i++) { before[i] = 0.25f; during[i] = 0.625f; after[i] = 0.125f; }
    for (int i = 0; i < 1600; i++) late[i] = 0.5f;
    int64_t cursor = 0;
    bool pass = true;

    /* Captured and drained before the pause: untouched. */
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, before, 3200, cursor);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, before, 3200, cursor);
    cursor += 3200;
    if (drain_all(buffer, &app) != 3200) pass = false;

    /* The pause starts exactly at a drain boundary. Both channels arrive in
       callbacks of different sizes and none of it drains before the resume. */
    ascolto_live_app_set_paused(&app, true);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, during, 1500, cursor);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, during, 1500, cursor);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, during + 1500, 1700, cursor + 1500);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, during + 1500, 1700, cursor + 1500);
    cursor += 3200;
    ascolto_live_app_set_paused(&app, false);

    /* Captured after the resume: untouched even though it drains together. */
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, after, 3200, cursor);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, after, 3200, cursor);
    cursor += 3200;
    if (drain_all(buffer, &app) != 6400) pass = false;

    /* Paused with one channel two callbacks ahead: the padded tail is silence too. */
    ascolto_live_app_set_paused(&app, true);
    float ahead[3200];
    for (int i = 0; i < 3200; i++) ahead[i] = 0.75f;
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, ahead, 3200, cursor);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, ahead, 1600, cursor);
    cursor += 3200;
    if (drain_all(buffer, &app) != 3200) pass = false;
    ascolto_live_app_set_paused(&app, false);

    /* Stopping while paused clears the session flag but must not unsilence the
       samples that are still queued. */
    ascolto_live_app_set_paused(&app, true);
    pthread_mutex_lock(&app.lock);
    app.state = ASCOLTO_STATE_STOPPING;
    app.session_paused = false; /* What stop_session_unlocked does before the drain. */
    pthread_mutex_unlock(&app.lock);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_SYS, late, 1600, cursor);
    ascolto_capture_buffer_push(buffer, ASCOLTO_CHANNEL_MIC, late, 1600, cursor);
    cursor += 1600;
    if (drain_all(buffer, &app) != 1600) pass = false;
    /* The harness has no Core Audio drain to complete the stop; go back to
       recording so free() takes the ordinary stop path. */
    pthread_mutex_lock(&app.lock);
    app.state = ASCOLTO_STATE_RECORDING;
    pthread_mutex_unlock(&app.lock);

    bool c_shape = cursor == 14400 && hook_calls == 5;
    bool c_paused = ascolto_capture_buffer_paused_samples(buffer) == 8000;
    bool c_len = app.files.mic_raw && app.files.sys_raw &&
                 ftell(app.files.mic_raw) == cursor * (int64_t)sizeof(float) &&
                 ftell(app.files.sys_raw) == cursor * (int64_t)sizeof(float);
    bool c_mic = raw_matches(app.files.mic_raw, 0, 3200, 0.25f) &&
                 raw_matches(app.files.mic_raw, 3200, 3200, 0.0f) &&
                 raw_matches(app.files.mic_raw, 9600, 4800, 0.0f) &&
                 raw_matches(app.files.mic_raw, 6400, 3200, 0.125f);
    bool c_sys = raw_matches(app.files.sys_raw, 0, 3200, 0.25f) &&
                 raw_matches(app.files.sys_raw, 3200, 3200, 0.0f) &&
                 raw_matches(app.files.sys_raw, 9600, 4800, 0.0f) &&
                 raw_matches(app.files.sys_raw, 6400, 3200, 0.125f);
    pass = pass && c_shape && c_paused && c_len && c_mic && c_sys;
    printf("[%s] Pause is recorded on the capture timeline and drains as silence on both channels\n",
           pass ? "PASS" : "FAIL");
    pthread_mutex_lock(&app.lock);
    app.capture_pause_hook = NULL;
    pthread_mutex_unlock(&app.lock);
    hook_buffer = NULL;
    ascolto_capture_buffer_free(buffer);
    ascolto_live_app_free(&app);
    return pass ? 0 : 1;
}

/* A live JSONL header exists before any caption: the summary must count turns,
   not the file, or an empty translation reads as completed. */
static int verify_live_summary_counts(const char* directory) {
    char path[1024];
    snprintf(path, sizeof(path), "%s/live-summary.jsonl", directory);
    FILE* file = fopen(path, "w");
    if (!file) return 1;
    fputs("{\"event\":\"live_translation_start\",\"provisional\":true}\n", file);
    fclose(file);
    int ok = -1, unavailable = -1;
    ascolto_live_translation_summary(path, &ok, &unavailable);
    bool pass = ok == 0 && unavailable == 0;
    file = fopen(path, "a");
    if (file) {
        fputs("{\"event\":\"live_translation\",\"text\":\"one\",\"translation\":{\"status\":\"ok\"}}\n"
              "{\"event\":\"live_translation\",\"text\":\"two\",\"translation\":{\"status\":\"unavailable\"}}\n"
              "{\"event\":\"live_translation\",\"text\":\"three\",\"translation\":{\"status\":\"ok\"}}\n", file);
        fclose(file);
    }
    ascolto_live_translation_summary(path, &ok, &unavailable);
    pass = pass && ok == 2 && unavailable == 1;
    printf("[%s] Live translation counts captions, not the JSONL header\n", pass ? "PASS" : "FAIL");
    unlink(path);
    return pass ? 0 : 1;
}

/* A live translation that cannot write its artifacts says so and keeps the
   session running; capture must never stop because the disk is broken. */
static int verify_live_write_failure(const char* directory) {
    ascolto_live_app_t app;
    if (init_app(&app, directory, "live-write")) return 1;
    char blocker[1024];
    snprintf(blocker, sizeof(blocker), "%s/live-blocker", directory);
    FILE* file = fopen(blocker, "w");
    if (!file) { ascolto_live_app_free(&app); return 1; }
    fputs("not a directory", file);
    fclose(file);
    /* The call folder cannot be created below a regular file. */
    snprintf(app.files.md_path, sizeof(app.files.md_path), "%s/sub/transcript.md", blocker);
    ascolto_live_runtime_t* runtime = ascolto_live_runtime_start(&app);
    char status[128] = {0}, text[128] = {0};
    bool active = false;
    if (runtime) ascolto_live_app_copy_live_state(&app, text, sizeof(text), status, sizeof(status), &active, NULL);
    bool pass = runtime != NULL && active &&
                strcmp(status, "Impossibile salvare la traduzione live") == 0;
    ascolto_live_runtime_stop(runtime);
    pass = pass && !app.live_active;
    printf("[%s] Live translation reports an unwritable artifact and keeps recording\n",
           pass ? "PASS" : "FAIL");
    ascolto_live_app_free(&app);
    return pass ? 0 : 1;
}

int main(void) {
    char directory[] = "/tmp/ascolto-regression.XXXXXX";
    if (!mkdtemp(directory)) return 1;
    int failures = verify_ui_snapshot(directory);
    failures += verify_committed_stop(directory, false);
    failures += verify_committed_stop(directory, true);
    failures += verify_overflow_time(directory);
    failures += verify_pause_timeline(directory);
    failures += verify_live_write_failure(directory);
    failures += verify_live_summary_counts(directory);
    printf("Regression result: %d failed\n", failures);
    return failures ? 1 : 0;
}