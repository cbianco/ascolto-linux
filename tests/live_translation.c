#include "ascolto/live_translation.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int checks;

#define CHECK(x) do { \
    if (!(x)) { fprintf(stderr, "live translation check failed at %d: %s\n", __LINE__, #x); exit(1); } \
    checks++; \
} while (0)

static void tone(float *samples, int start, int count) {
    for (int i = 0; i < count; i++)
        samples[start + i] = 0.1f * sinf(2.0f * 3.14159265358979323846f * 440.0f * (float)i / 16000.0f);
}

typedef struct {
    int turns;
    int counts[8];
    double starts[8], ends[8];
    float peak[8];
} turn_log_t;

static void on_turn(const float *pcm, int count, double start_s, double end_s, void *ctx) {
    turn_log_t *log = ctx;
    if (log->turns >= 8) return;
    int index = log->turns++;
    log->counts[index] = count;
    log->starts[index] = start_s;
    log->ends[index] = end_s;
    float peak = 0;
    for (int i = 0; i < count; i++) {
        float value = fabsf(pcm[i]);
        if (value > peak) peak = value;
    }
    log->peak[index] = peak;
}

static void feed_chunks(ascolto_live_vad_t *vad, const float *samples, int count,
                        int chunk, turn_log_t *log) {
    for (int position = 0; position < count; position += chunk) {
        int n = count - position;
        if (n > chunk) n = chunk;
        ascolto_live_vad_feed(vad, samples + position, n, on_turn, log);
    }
}

static void test_vad_one_turn(void) {
    const int total = ASCOLTO_SAMPLE_RATE * 2;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, ASCOLTO_SAMPLE_RATE / 2, ASCOLTO_SAMPLE_RATE);
    ascolto_live_vad_config_t config = ascolto_live_vad_default_config();
    ascolto_live_vad_t *vad = ascolto_live_vad_create(&config);
    CHECK(vad);
    turn_log_t log = {0};
    feed_chunks(vad, samples, total, 123, &log);
    ascolto_live_vad_flush(vad, on_turn, &log);
    CHECK(log.turns == 1);
    CHECK(log.starts[0] > 0.33 && log.starts[0] < 0.44);
    CHECK(log.ends[0] > 1.52 && log.ends[0] < 1.70);
    CHECK(log.counts[0] > ASCOLTO_SAMPLE_RATE && log.counts[0] < ASCOLTO_SAMPLE_RATE * 3 / 2);
    CHECK(log.peak[0] > 0.05f);
    ascolto_live_vad_destroy(vad);
    free(samples);
}

static void test_vad_max_turn(void) {
    const int total = ASCOLTO_SAMPLE_RATE * 3;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 0, total);
    ascolto_live_vad_config_t config = ascolto_live_vad_default_config();
    config.max_turn_s = 1.0;
    ascolto_live_vad_t *vad = ascolto_live_vad_create(&config);
    CHECK(vad);
    turn_log_t log = {0};
    feed_chunks(vad, samples, total, 320, &log);
    ascolto_live_vad_flush(vad, on_turn, &log);
    CHECK(log.turns >= 2);
    for (int i = 0; i < log.turns; i++) {
        CHECK(log.ends[i] > log.starts[i]);
        CHECK(log.ends[i] - log.starts[i] <= 1.2);
        if (i) CHECK(log.starts[i] >= log.ends[i - 1] - 0.02);
    }
    ascolto_live_vad_destroy(vad);
    free(samples);
}

static void test_vad_short_blip(void) {
    const int total = ASCOLTO_SAMPLE_RATE;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 100, ASCOLTO_SAMPLE_RATE / 10);
    ascolto_live_vad_t *vad = ascolto_live_vad_create(NULL);
    CHECK(vad);
    turn_log_t log = {0};
    feed_chunks(vad, samples, total, 160, &log);
    ascolto_live_vad_flush(vad, on_turn, &log);
    CHECK(log.turns == 0);
    ascolto_live_vad_destroy(vad);
    free(samples);
}

static void test_vad_flush(void) {
    const int total = ASCOLTO_SAMPLE_RATE;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 0, total);
    ascolto_live_vad_t *vad = ascolto_live_vad_create(NULL);
    CHECK(vad);
    turn_log_t log = {0};
    feed_chunks(vad, samples, total, 500, &log);
    CHECK(log.turns == 0);
    ascolto_live_vad_flush(vad, on_turn, &log);
    CHECK(log.turns == 1);
    CHECK(log.starts[0] >= 0 && log.starts[0] < 0.02);
    CHECK(log.ends[0] > 0.98 && log.ends[0] < 1.18);
    ascolto_live_vad_destroy(vad);
    free(samples);
}

typedef struct {
    int calls;
    int fail_on;
    bool empty_on;
} sentence_translate_t;

static int sentence_translate(void *ctx, const char *text, const char *source_language,
                              char *translated, size_t translated_cap,
                              char *error, size_t error_cap) {
    sentence_translate_t *fake = ctx;
    (void)source_language;
    fake->calls++;
    if (fake->fail_on == fake->calls) {
        if (error && error_cap) snprintf(error, error_cap, "failed");
        return -1;
    }
    if (fake->empty_on && fake->empty_on == fake->calls) {
        snprintf(translated, translated_cap, "%s", "");
        return 0;
    }
    snprintf(translated, translated_cap, "[%s]", text);
    return 0;
}

/* The portable sentence loop is the pipeline's all-or-nothing translation. */
static void test_translate_sentences(void) {
    char out[256] = {0};
    sentence_translate_t fake = {0};
    CHECK(ascolto_live_translate_sentences(sentence_translate, &fake,
                                           "Hello. How are you?", "en",
                                           out, sizeof(out)) == 0);
    CHECK(fake.calls == 2);
    CHECK(strcmp(out, "[Hello.] [How are you?]") == 0);

    fake.calls = 0;
    fake.fail_on = 2;
    out[0] = 'x';
    CHECK(ascolto_live_translate_sentences(sentence_translate, &fake,
                                           "Hello. How are you?", "en",
                                           out, sizeof(out)) != 0);
    CHECK(out[0] == '\0');

    fake.calls = 0;
    fake.fail_on = 0;
    fake.empty_on = 1;
    out[0] = 'x';
    CHECK(ascolto_live_translate_sentences(sentence_translate, &fake,
                                           "Hello. How are you?", "en",
                                           out, sizeof(out)) != 0);
    CHECK(out[0] == '\0');

    fake.calls = 0;
    fake.empty_on = 0;
    char tiny[4] = {0};
    CHECK(ascolto_live_translate_sentences(sentence_translate, &fake,
                                           "Hello. How are you?", "en",
                                           tiny, sizeof(tiny)) != 0);
    CHECK(tiny[0] == '\0');
}

static void test_queue(void) {
    ascolto_live_queue_t *queue = ascolto_live_queue_create(10);
    CHECK(queue);
    float input[16], output[16];
    for (int i = 0; i < 12; i++) input[i] = (float)i;
    CHECK(ascolto_live_queue_push(queue, input, 12) == 10);
    CHECK(ascolto_live_queue_available(queue) == 10);
    CHECK(ascolto_live_queue_dropped(queue) == 2);
    CHECK(ascolto_live_queue_pop(queue, output, 4) == 4);
    for (int i = 0; i < 4; i++) CHECK(output[i] == (float)i);
    CHECK(ascolto_live_queue_available(queue) == 6);
    for (int i = 0; i < 5; i++) input[i] = 100.0f + (float)i;
    CHECK(ascolto_live_queue_push(queue, input, 5) == 4);
    CHECK(ascolto_live_queue_dropped(queue) == 3);
    CHECK(ascolto_live_queue_pop(queue, output, 16) == 10);
    CHECK(output[0] == 4.0f && output[5] == 9.0f && output[6] == 100.0f && output[9] == 103.0f);
    /* Lost input is reported only once the retained samples have drained. */
    float overflow_in[40] = {0};
    CHECK(ascolto_live_queue_push(queue, overflow_in, 40) == 10);
    CHECK(ascolto_live_queue_take_gap(queue) == 0);
    while (ascolto_live_queue_pop(queue, output, 4) > 0) {}
    CHECK(ascolto_live_queue_take_gap(queue) == 33); /* 2 + 1 + 30 lost */
    CHECK(ascolto_live_queue_take_gap(queue) == 0);
    ascolto_live_queue_reset(queue);
    CHECK(ascolto_live_queue_available(queue) == 0);
    ascolto_live_queue_destroy(queue);
}

static void test_sentences(void) {
    char segments[ASCOLTO_TRANSLATION_SEGMENTS_MAX][ASCOLTO_TRANSLATION_SEGMENT_MAX];
    int count = ascolto_translation_split_sentences("Hello. How are you? Fine!", segments,
                                                    ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(count == 3);
    CHECK(strcmp(segments[0], "Hello.") == 0);
    CHECK(strcmp(segments[1], "How are you?") == 0);
    CHECK(strcmp(segments[2], "Fine!") == 0);

    count = ascolto_translation_split_sentences("No punctuation here", segments,
                                                ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(count == 1);
    CHECK(strcmp(segments[0], "No punctuation here") == 0);

    count = ascolto_translation_split_sentences("  One.  Two.  ", segments,
                                                ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(count == 2);
    CHECK(strcmp(segments[0], "One.") == 0);
    CHECK(strcmp(segments[1], "Two.") == 0);

    CHECK(ascolto_translation_split_sentences("", segments,
                                              ASCOLTO_TRANSLATION_SEGMENTS_MAX) == 0);

    char long_text[900];
    memset(long_text, 'a', sizeof(long_text));
    long_text[400] = ' ';
    long_text[401] = 'b';
    long_text[sizeof(long_text) - 1] = '\0';
    count = ascolto_translation_split_sentences(long_text, segments,
                                                ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(count == 2);
    for (int i = 0; i < count; i++)
        CHECK(strlen(segments[i]) < ASCOLTO_TRANSLATION_SEGMENT_MAX);

    /* More sentences than the caller asked for: the remainder is reported. */
    char many[4096] = {0};
    for (int i = 0; i < 40; i++) strcat(many, "Yes. ");
    strcat(many, "Last sentence. ");
    const char *rest = NULL;
    count = ascolto_translation_split_sentences_ex(many, segments, ASCOLTO_TRANSLATION_SEGMENTS_MAX, &rest);
    CHECK(count == ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(rest && strstr(rest, "Last sentence."));
    count = ascolto_translation_split_sentences(many, segments, ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(count == ASCOLTO_TRANSLATION_SEGMENTS_MAX);

    /* A long word with multibyte characters keeps every byte sequence whole. */
    char wide[1400];
    int used = 0;
    for (int i = 0; i < 400 && used + 2 < (int)sizeof(wide); i++) {
        wide[used++] = (char)0xC3; /* "è" */
        wide[used++] = (char)0xA8;
    }
    wide[used] = '\0';
    count = ascolto_translation_split_sentences(wide, segments, ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    CHECK(count >= 1);
    size_t total = 0;
    for (int i = 0; i < count; i++) {
        size_t length = strlen(segments[i]);
        CHECK((length % 2) == 0);
        for (size_t n = 0; n < length; n += 2)
            CHECK((unsigned char)segments[i][n] == 0xC3 && (unsigned char)segments[i][n + 1] == 0xA8);
        total += length;
    }
    CHECK(total == (size_t)used);
}


typedef struct {
    int transcribe_calls;
    int translate_calls;
    int captions;
    int fail_on_translate;
    char source[2048];
    char translated[4096];
    char language[16];
    bool translated_ok;
    double start_s, end_s;
    double starts[4], ends[4];
    pthread_mutex_t gate;
    pthread_cond_t gate_ready;
    bool gate_enabled, gate_reached, gate_open;
} pipeline_log_t;

static int fake_transcribe(void *ctx, const float *pcm, int count, char *text,
                           size_t text_cap, char *language, size_t language_cap) {
    (void)pcm; (void)count;
    pipeline_log_t *log = ctx;
    log->transcribe_calls++;
    if (log->gate_enabled) {
        /* Holds the worker inside the recognizer so the queue fills on purpose. */
        pthread_mutex_lock(&log->gate);
        log->gate_reached = true;
        pthread_cond_broadcast(&log->gate_ready);
        while (!log->gate_open) pthread_cond_wait(&log->gate_ready, &log->gate);
        pthread_mutex_unlock(&log->gate);
    }
    snprintf(text, text_cap, "Hello. How are you?");
    snprintf(language, language_cap, "en");
    return 0;
}

static int fake_translate(void *ctx, const char *text, const char *source_language,
                          char *translated, size_t translated_cap, char *error,
                          size_t error_cap) {
    (void)source_language; (void)error; (void)error_cap;
    pipeline_log_t *log = ctx;
    log->translate_calls++;
    if (log->fail_on_translate == log->translate_calls) return -1;
    snprintf(translated, translated_cap, "%s",
             strncmp(text, "Hello", 5) == 0 ? "Ciao." : "Come stai?");
    return 0;
}

static void fake_caption(void *ctx, double start_s, double end_s, const char *source,
                         const char *translated, const char *language, bool translated_ok) {
    pipeline_log_t *log = ctx;
    if (log->captions < 4) {
        log->starts[log->captions] = start_s;
        log->ends[log->captions] = end_s;
    }
    log->captions++;
    log->start_s = start_s;
    log->end_s = end_s;
    snprintf(log->source, sizeof(log->source), "%s", source);
    snprintf(log->translated, sizeof(log->translated), "%s", translated);
    snprintf(log->language, sizeof(log->language), "%s", language);
    log->translated_ok = translated_ok;
}

static char long_text_buffer[8192];
static int long_text_transcribe(void *ctx, const float *pcm, int count, char *text,
                                size_t text_cap, char *language, size_t language_cap) {
    (void)ctx; (void)pcm; (void)count;
    snprintf(text, text_cap, "%s", long_text_buffer);
    snprintf(language, language_cap, "en");
    return 0;
}

static void test_pipeline(void) {
    const int total = ASCOLTO_SAMPLE_RATE * 3 / 2;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 0, ASCOLTO_SAMPLE_RATE);
    pipeline_log_t log = {0};
    ascolto_live_pipeline_t *pipeline = ascolto_live_pipeline_create(
        NULL, fake_transcribe, fake_translate, fake_caption, &log);
    CHECK(pipeline);
    ascolto_live_pipeline_feed(pipeline, samples, total);
    ascolto_live_pipeline_flush(pipeline);
    CHECK(log.transcribe_calls == 1);
    CHECK(log.translate_calls == 2);
    CHECK(log.captions == 1);
    CHECK(strcmp(log.source, "Hello. How are you?") == 0);
    CHECK(strcmp(log.translated, "Ciao. Come stai?") == 0);
    CHECK(strcmp(log.language, "en") == 0);
    CHECK(log.translated_ok);
    CHECK(log.start_s >= 0.0 && log.start_s < 0.02);
    CHECK(log.end_s > 1.0 && log.end_s < 1.2);
    ascolto_live_pipeline_destroy(pipeline);
    free(samples);
}

/* 33 sentences must not be published as a complete translation of 32. */
static void test_pipeline_long_text(void) {
    pipeline_log_t log = {0};
    ascolto_live_pipeline_t *pipeline = ascolto_live_pipeline_create(
        NULL, long_text_transcribe, fake_translate, fake_caption, &log);
    CHECK(pipeline);
    float samples[ASCOLTO_SAMPLE_RATE];
    tone(samples, 0, ASCOLTO_SAMPLE_RATE);
    ascolto_live_pipeline_feed(pipeline, samples, ASCOLTO_SAMPLE_RATE);
    ascolto_live_pipeline_flush(pipeline);
    CHECK(log.captions == 1);
    /* All 34 sentences passed the translator, not the first 32. */
    CHECK(log.translate_calls == 34);
    CHECK(log.translated_ok);
    int ciao = 0, last = 0;
    for (const char *found = log.translated; (found = strstr(found, "Ciao.")) != NULL; found++) ciao++;
    for (const char *found = log.translated; (found = strstr(found, "Come stai?")) != NULL; found++) last++;
    CHECK(ciao == 0);
    CHECK(last == 34);   /* 33 "Yes." plus "Last sentence." */
    ascolto_live_pipeline_destroy(pipeline);
}

static void test_pipeline_translation_failure(void) {
    const int total = ASCOLTO_SAMPLE_RATE;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 0, total);
    pipeline_log_t log = {0};
    log.fail_on_translate = 2;
    ascolto_live_pipeline_t *pipeline = ascolto_live_pipeline_create(
        NULL, fake_transcribe, fake_translate, fake_caption, &log);
    CHECK(pipeline);
    ascolto_live_pipeline_feed(pipeline, samples, total);
    ascolto_live_pipeline_flush(pipeline);
    CHECK(log.captions == 1);
    CHECK(!log.translated_ok);
    CHECK(log.translated[0] == '\0');
    CHECK(strcmp(log.source, "Hello. How are you?") == 0);
    ascolto_live_pipeline_destroy(pipeline);
    free(samples);
}


static void test_worker(void) {
    const int total = ASCOLTO_SAMPLE_RATE * 3 / 2;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 0, ASCOLTO_SAMPLE_RATE);
    pipeline_log_t log = {0};
    ascolto_live_worker_t *worker = ascolto_live_worker_create(
        NULL, ASCOLTO_SAMPLE_RATE * 3, fake_transcribe, fake_translate, fake_caption, &log);
    CHECK(worker);
    CHECK(ascolto_live_worker_start(worker) == 0);
    CHECK(ascolto_live_worker_start(worker) != 0);
    for (int position = 0; position < total; position += 97) {
        int n = total - position;
        if (n > 97) n = 97;
        CHECK(ascolto_live_worker_feed(worker, samples + position, n) == n);
    }
    ascolto_live_worker_stop(worker);
    CHECK(log.captions == 1);
    CHECK(strcmp(log.translated, "Ciao. Come stai?") == 0);
    CHECK(ascolto_live_worker_dropped(worker) == 0);
    ascolto_live_worker_destroy(worker);
    free(samples);
}

static void test_worker_overflow(void) {
    const int total = ASCOLTO_SAMPLE_RATE;
    float *samples = calloc((size_t)total, sizeof(float));
    CHECK(samples);
    tone(samples, 0, total);
    pipeline_log_t log = {0};
    ascolto_live_worker_t *worker = ascolto_live_worker_create(
        NULL, ASCOLTO_FRAME_SAMPLES, fake_transcribe, fake_translate, fake_caption, &log);
    CHECK(worker);
    CHECK(ascolto_live_worker_feed(worker, samples, total) == ASCOLTO_FRAME_SAMPLES);
    CHECK(ascolto_live_worker_dropped(worker) == (uint64_t)(total - ASCOLTO_FRAME_SAMPLES));
    CHECK(ascolto_live_worker_start(worker) == 0);
    ascolto_live_worker_stop(worker);
    CHECK(log.captions == 0);
    ascolto_live_worker_destroy(worker);
    free(samples);
}

/* Lost input keeps its duration: the next turn lands where it was spoken. */
static void test_vad_gap_keeps_time(void) {
    const int second = ASCOLTO_SAMPLE_RATE;
    float speech[ASCOLTO_SAMPLE_RATE], silence[ASCOLTO_SAMPLE_RATE];
    memset(silence, 0, sizeof(silence));
    tone(speech, 0, second);
    ascolto_live_vad_config_t config = ascolto_live_vad_default_config();
    ascolto_live_vad_t *vad = ascolto_live_vad_create(&config);
    CHECK(vad);
    turn_log_t log = {0};
    ascolto_live_vad_feed(vad, speech, second, on_turn, &log);
    ascolto_live_vad_feed(vad, silence, second, on_turn, &log);
    CHECK(log.turns == 1);
    /* Three seconds of the question were never delivered. */
    ascolto_live_vad_skip(vad, 3 * second, on_turn, &log);
    ascolto_live_vad_feed(vad, speech, second, on_turn, &log);
    ascolto_live_vad_feed(vad, silence, second, on_turn, &log);
    CHECK(log.turns == 2);
    CHECK(fabs(log.starts[1] - 4.88) < 0.15);
    CHECK(fabs(log.ends[1] - 6.12) < 0.15);
    ascolto_live_vad_destroy(vad);
}

/* Waits for room one sample at a time so no fixture sample is folded into the gap. */
static void feed_waiting(ascolto_live_worker_t *worker, const float *pcm, int count) {
    for (int i = 0; i < count; i++)
        while (ascolto_live_worker_feed(worker, pcm + i, 1) != 1) usleep(1000);
}

static void wait_gate_reached(pipeline_log_t *log) {
    for (int i = 0; i < 5000; i++) {
        pthread_mutex_lock(&log->gate);
        bool reached = log->gate_reached;
        pthread_mutex_unlock(&log->gate);
        if (reached) return;
        usleep(1000);
    }
    CHECK(false);
}

/* A full queue drops the newest samples; the worker must still place the next
 * turn on the call's timeline instead of sliding it earlier. */
static void test_worker_overflow_keeps_time(void) {
    const int second = ASCOLTO_SAMPLE_RATE;
    float *speech = calloc((size_t)second, sizeof(float));
    float *silence = calloc((size_t)second, sizeof(float));
    CHECK(speech && silence);
    tone(speech, 0, second);
    pipeline_log_t log = {0};
    CHECK(!pthread_mutex_init(&log.gate, NULL));
    CHECK(!pthread_cond_init(&log.gate_ready, NULL));
    log.gate_enabled = true;
    ascolto_live_worker_t *worker = ascolto_live_worker_create(
        NULL, 2 * second, fake_transcribe, fake_translate, fake_caption, &log);
    CHECK(worker);
    CHECK(ascolto_live_worker_start(worker) == 0);
    /* 1s speech + 1s silence reach the recognizer, which then holds the worker. */
    CHECK(ascolto_live_worker_feed(worker, speech, second) == second);
    CHECK(ascolto_live_worker_feed(worker, silence, second) == second);
    wait_gate_reached(&log);
    /* Four more seconds are offered while nothing is consumed: the queue keeps
       two and the rest is lost, but all four happened on the call's timeline. */
    for (int i = 0; i < 4; i++) ascolto_live_worker_feed(worker, silence, second);
    CHECK(ascolto_live_worker_dropped(worker) >= (uint64_t)second);
    pthread_mutex_lock(&log.gate);
    log.gate_open = true;
    pthread_cond_broadcast(&log.gate_ready);
    pthread_mutex_unlock(&log.gate);
    feed_waiting(worker, speech, second);
    feed_waiting(worker, silence, second);
    ascolto_live_worker_stop(worker);
    CHECK(log.captions == 2);
    /* 1s speech + 1s silence + 4s offered + 1s speech, minus the 120ms pre-roll:
       the lost input must not slide the second caption earlier. */
    CHECK(fabs(log.starts[1] - 5.88) < 0.15);
    CHECK(fabs(log.ends[1] - 7.12) < 0.15);
    ascolto_live_worker_destroy(worker);
    pthread_cond_destroy(&log.gate_ready);
    pthread_mutex_destroy(&log.gate);
    free(speech);
    free(silence);
}

/* Every byte sequence left in the panel must be a whole character. */
static bool valid_utf8(const char *text) {
    const unsigned char *p = (const unsigned char *)text;
    while (*p) {
        int extra = *p < 0x80 ? 0 : (*p & 0xE0) == 0xC0 ? 1 : (*p & 0xF0) == 0xE0 ? 2 : (*p & 0xF8) == 0xF0 ? 3 : -1;
        if (extra < 0) return false;
        p++;
        for (int i = 0; i < extra; i++, p++)
            if ((*p & 0xC0) != 0x80) return false;
    }
    return true;
}

/* The store gives every turn a stable per-channel ID and finds it back. */
static void test_turn_store_ids(void) {
    ascolto_live_turns_t turns = {0};
    ascolto_live_turns_reset(&turns);
    CHECK(turns.count == 0);
    CHECK(ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 1) == NULL);

    uint32_t sys_one = ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 1.0, 2.5,
                                                  "en", "First.", "Primo.");
    uint32_t mic_one = ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 2.0, 3.0,
                                                  "it", "Secondo.", NULL);
    uint32_t sys_two = ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 4.0, 5.0,
                                                  "en", "Third.", "");
    /* Ordinals start at 1 and count per channel. */
    CHECK(sys_one == 1 && mic_one == 1 && sys_two == 2);
    CHECK(turns.count == 3);

    ascolto_live_turn_t *found = ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 2);
    CHECK(found != NULL && !strcmp(found->text, "Third."));
    CHECK(found->channel == ASCOLTO_CHANNEL_SYS && found->ordinal == 2);
    CHECK(found->state == ASCOLTO_LIVE_TURN_DRAFT);
    CHECK(found->start_s == 4.0 && found->end_s == 5.0);
    CHECK(ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_MIC, 2) == NULL);
    CHECK(ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 3) == NULL);
    CHECK(ascolto_live_turns_find(NULL, ASCOLTO_CHANNEL_SYS, 1) == NULL);
    CHECK(ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 0) == NULL);

    /* Only a non-empty translation is a translation. */
    CHECK(turns.turns[0].translated && !strcmp(turns.turns[0].translation, "Primo."));
    CHECK(!turns.turns[1].translated && !turns.turns[1].translation[0]);
    CHECK(!turns.turns[2].translated && !turns.turns[2].translation[0]);

    /* An empty source is not a turn and consumes no ordinal. */
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 6.0, 7.0, "en", "", "x") == 0);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 6.0, 7.0, "en", NULL, NULL) == 0);
    CHECK(turns.count == 3 && turns.next_ordinal[ASCOLTO_CHANNEL_SYS] == 2);

    /* A new session starts empty and starts its ordinals again. */
    ascolto_live_turns_reset(&turns);
    CHECK(turns.count == 0 && turns.next_ordinal[0] == 0 && turns.next_ordinal[1] == 0);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0.0, 1.0, "en", "Again.", NULL) == 1);
}

/* A full store drops the oldest turn whole and never reuses a dropped ID. */
static void test_turn_store_eviction(void) {
    ascolto_live_turns_t turns = {0};
    char text[32];
    for (int index = 0; index < ASCOLTO_LIVE_TURNS_MAX + 5; index++) {
        snprintf(text, sizeof(text), "Turn %d.", index);
        CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, index, index + 1, "en",
                                        text, NULL) == (uint32_t)index + 1);
    }
    CHECK(turns.count == ASCOLTO_LIVE_TURNS_MAX);
    CHECK(!strcmp(turns.turns[0].text, "Turn 5."));
    CHECK(turns.turns[turns.count - 1].ordinal == ASCOLTO_LIVE_TURNS_MAX + 5);
    /* Insertion order is kept and every later ordinal keeps increasing. */
    for (int index = 1; index < turns.count; index++)
        CHECK(turns.turns[index].ordinal == turns.turns[index - 1].ordinal + 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 99, 100, "en", "Next.", NULL) ==
          ASCOLTO_LIVE_TURNS_MAX + 6);
    CHECK(turns.count == ASCOLTO_LIVE_TURNS_MAX);
    CHECK(ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 1) == NULL);
    CHECK(ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, ASCOLTO_LIVE_TURNS_MAX + 6) != NULL);
    /* The microphone channel has its own counter. */
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 100, 101, "it", "Mia.", NULL) == 1);
}

/* Long text and language are cut at a character, never inside one. */
static void test_turn_store_truncates_utf8(void) {
    ascolto_live_turns_t turns = {0};
    char big[4096];
    size_t used = 0;
    for (int index = 0; index < 2000; index++) {
        big[used++] = (char)0xC3;
        big[used++] = (char)0xA8;
    }
    big[used] = '\0';
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 0, 1,
                                    "english-language-code", big, big) == 1);
    const ascolto_live_turn_t *turn = &turns.turns[0];
    CHECK(strlen(turn->text) + 1 <= ASCOLTO_LIVE_TURN_TEXT_MAX);
    CHECK(strlen(turn->text) >= ASCOLTO_LIVE_TURN_TEXT_MAX - 2);
    CHECK(valid_utf8(turn->text));
    CHECK(strlen(turn->text) % 2 == 0);
    CHECK(strlen(turn->translation) == strlen(turn->text));
    CHECK(valid_utf8(turn->translation) && turn->translated);
    CHECK(strlen(turn->language) == ASCOLTO_LIVE_TURN_LANGUAGE_MAX - 1);

    /* One turn longer than the whole store still fits, cut at a character. */
    ascolto_live_turns_reset(&turns);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 1, "it", big, NULL) == 1);
    CHECK(turns.count == 1 && valid_utf8(turns.turns[0].text));
}

/* A refinement replaces the text in place and keeps the turn addressable. */
static void test_turn_store_replace(void) {
    ascolto_live_turns_t turns = {0};
    CHECK(!ascolto_live_turns_replace(NULL, ASCOLTO_CHANNEL_SYS, 1, "x"));
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 1, "en",
                                    "draft text", "bozza") == 1);
    ascolto_live_turn_t *turn = ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 1);
    CHECK(turn != NULL && turn->translated && turn->state == ASCOLTO_LIVE_TURN_DRAFT);

    /* Not found, empty and whitespace-only leave the turn untouched. */
    CHECK(!ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 2, "other"));
    CHECK(!ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_MIC, 1, "other"));
    CHECK(!ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, ""));
    CHECK(!ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, " \t\n "));
    CHECK(!ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, NULL));
    CHECK(!strcmp(turn->text, "draft text") && turn->translated);
    CHECK(turn->state == ASCOLTO_LIVE_TURN_DRAFT);

    /* A changed text trims, refines and drops the stale translation. */
    CHECK(ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, "  refined  "));
    CHECK(!strcmp(turn->text, "refined"));
    CHECK(turn->state == ASCOLTO_LIVE_TURN_REFINED);
    CHECK(!turn->translated && !turn->translation[0]);

    /* The identical text keeps its translation. */
    snprintf(turn->translation, sizeof(turn->translation), "%s", "rifinito");
    turn->translated = true;
    CHECK(ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, "refined"));
    CHECK(turn->translated && !strcmp(turn->translation, "rifinito"));
    CHECK(turn->state == ASCOLTO_LIVE_TURN_REFINED);
    CHECK(ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, "changed"));
    CHECK(!turn->translated && !turn->translation[0]);

    /* A long refinement is cut at a character, never inside one. */
    char big[4096];
    size_t used = 0;
    for (int index = 0; index < 2000; index++) {
        big[used++] = (char)0xC3;
        big[used++] = (char)0xA8;
    }
    big[used] = '\0';
    CHECK(ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, big));
    CHECK(strlen(turn->text) >= ASCOLTO_LIVE_TURN_TEXT_MAX - 2);
    CHECK(strlen(turn->text) + 1 <= ASCOLTO_LIVE_TURN_TEXT_MAX);
    CHECK(valid_utf8(turn->text) && strlen(turn->text) % 2 == 0);
}

/* A translation is stored only for the exact text it was made from. */
static void test_turn_store_set_translation(void) {
    ascolto_live_turns_t turns = {0};
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 2, "en",
                                    "draft text", NULL) == 1);
    ascolto_live_turn_t *turn = ascolto_live_turns_find(&turns, ASCOLTO_CHANNEL_SYS, 1);
    CHECK(turn != NULL && !turn->translated);

    CHECK(!ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_SYS, 1, "other",
                                              "traduzione", true));
    CHECK(!ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_SYS, 1, "draft text",
                                              "traduzione", false));
    CHECK(!ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_SYS, 1, "draft text",
                                              "", true));
    CHECK(!ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_MIC, 1, "draft text",
                                              "traduzione", true));
    CHECK(!turn->translated && !turn->translation[0]);

    CHECK(ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_SYS, 1, "draft text",
                                             "traduzione", true));
    CHECK(turn->translated && !strcmp(turn->translation, "traduzione"));

    /* A newer refinement invalidates the old source, so its translation stays. */
    CHECK(ascolto_live_turns_replace(&turns, ASCOLTO_CHANNEL_SYS, 1, "refined text"));
    CHECK(!turn->translated && !turn->translation[0]);
    CHECK(!ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_SYS, 1, "draft text",
                                              "vecchia", true));
    CHECK(!turn->translated && !turn->translation[0]);
    CHECK(ascolto_live_turns_set_translation(&turns, ASCOLTO_CHANNEL_SYS, 1, "refined text",
                                             "nuova", true));
    CHECK(turn->translated && !strcmp(turn->translation, "nuova"));
}

/* The window ends at the refined turn and never reaches past the watermark. */
static void test_plan_window(void) {
    ascolto_live_turns_t turns = {0};
    ascolto_live_window_t window = {0};
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 5, "en", "One.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 5, 8, "it", "Due.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 10, 12, "en", "Three.", NULL) == 2);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 20, 22, "en", "Four.", NULL) == 3);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 28, 30, "en", "Five.", NULL) == 4);

    CHECK(!ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_SYS, 9, 30, 0, &window));
    CHECK(!ascolto_live_plan_window(NULL, ASCOLTO_CHANNEL_SYS, 4, 30, 0, &window));
    CHECK(!ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_SYS, 4, 30, 0, NULL));

    /* 30 s reaches back to the first turn. */
    CHECK(ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_SYS, 4, 30, 0, &window));
    CHECK(window.start_s == 0 && window.end_s == 30);
    /* A 10 s window starts at the turn inside it; the other channel is ignored. */
    CHECK(ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_SYS, 4, 10, 0, &window));
    CHECK(window.start_s == 20 && window.end_s == 30);
    /* The final watermark wins over the size limit. */
    CHECK(ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_SYS, 4, 30, 21, &window));
    CHECK(window.start_s == 28 && window.end_s == 30);
    CHECK(ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_SYS, 4, 30, 0.5, &window));
    CHECK(window.start_s == 10 && window.end_s == 30);

    /* One 40 s turn is longer than the window: start inside it. */
    ascolto_live_turns_reset(&turns);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 0, 40, "it", "Lunga.", NULL) == 1);
    CHECK(ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_MIC, 1, 30, 0, &window));
    CHECK(window.start_s == 10 && window.end_s == 40);
    CHECK(ascolto_live_plan_window(&turns, ASCOLTO_CHANNEL_MIC, 1, 30, 39, &window));
    CHECK(window.start_s == 39 && window.end_s == 40);
}

/* The coalescing queue plans from the earliest unattempted turn and catches up
 * in contiguous windows when the backlog is longer than one window. */
static void test_plan_catchup(void) {
    ascolto_live_turns_t turns = {0};
    ascolto_live_window_t window = {0};
    uint32_t last = 0;

    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 5, "en", "One.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 10, 12, "en", "Two.", NULL) == 2);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 20, 22, "en", "Three.", NULL) == 3);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 28, 30, "en", "Four.", NULL) == 4);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 1, 3, "it", "Mia.", NULL) == 1);

    /* Normal: the window ends at the newest turn and reaches back for context. */
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 0, 30, 0, &window, &last));
    CHECK(window.start_s == 0 && window.end_s == 30 && last == 4);
    /* A narrower window includes an attempted turn as context. */
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 2, 10, 0, &window, &last));
    CHECK(window.start_s == 20 && window.end_s == 30 && last == 4);
    /* The final watermark wins when it is later than the context limit. */
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 3, 30, 21, &window, &last));
    CHECK(window.start_s == 28 && window.end_s == 30 && last == 4);

    /* Catch-up: contiguous windows of at most max_s from the earliest backlog. */
    ascolto_live_turns_reset(&turns);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 5, "en", "One.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 10, 15, "en", "Two.", NULL) == 2);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 20, 25, "en", "Three.", NULL) == 3);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 30, 35, "en", "Four.", NULL) == 4);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 40, 45, "en", "Five.", NULL) == 5);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 1, 3, "it", "Mia.", NULL) == 1);

    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 0, 20, 0, &window, &last));
    CHECK(window.start_s == 0 && window.end_s == 15 && last == 2);
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 2, 20, 0, &window, &last));
    CHECK(window.start_s == 20 && window.end_s == 35 && last == 4);
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 4, 20, 0, &window, &last));
    CHECK(window.start_s == 30 && window.end_s == 45 && last == 5);

    /* The other channel is planned independently. */
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_MIC, 0, 20, 0, &window, &last));
    CHECK(window.start_s == 1 && window.end_s == 3 && last == 1);

    /* Nothing left to attempt, an empty channel or a missing output do nothing. */
    CHECK(!ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 5, 20, 0, &window, &last));
    ascolto_live_turns_reset(&turns);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 0, 1, "it", "Solo.", NULL) == 1);
    CHECK(!ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 0, 20, 0, &window, &last));
    CHECK(!ascolto_live_plan_catchup(NULL, ASCOLTO_CHANNEL_MIC, 0, 20, 0, &window, &last));
    CHECK(!ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_MIC, 0, 20, 0, NULL, &last));
    CHECK(!ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_MIC, 0, 20, 0, &window, NULL));

    /* A single turn longer than the window is clipped and attempted once. */
    ascolto_live_turns_reset(&turns);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 40, "en", "Long.", NULL) == 1);
    CHECK(ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 0, 20, 0, &window, &last));
    CHECK(window.start_s == 0 && window.end_s == 20 && last == 1);
    CHECK(!ascolto_live_plan_catchup(&turns, ASCOLTO_CHANNEL_SYS, 1, 20, 0, &window, &last));
}

/* New words land on the turn whose range holds their midpoint. */
static void test_assign_words(void) {
    ascolto_live_turns_t turns = {0};
    ascolto_live_window_t window = {0, 5};
    ascolto_live_turn_text_t out[4];
    ascolto_stt_word_t words[5];
    memset(words, 0, sizeof(words));

    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 2, "en", "One.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_MIC, 3, 5, "it", "Altro.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 3, 5, "en", "Two.", NULL) == 2);
    /* Outside the window: not considered. */
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 7, 9, "en", "Late.", NULL) == 3);

    snprintf(words[0].text, sizeof(words[0].text), " Lead");
    words[0].start_s = -0.5f;
    words[0].end_s = -0.1f;
    snprintf(words[1].text, sizeof(words[1].text), " One");
    words[1].start_s = 1.0f;
    words[1].end_s = 1.4f;
    snprintf(words[2].text, sizeof(words[2].text), " Gap");
    words[2].start_s = 2.4f;
    words[2].end_s = 2.8f;
    snprintf(words[3].text, sizeof(words[3].text), " Two");
    words[3].start_s = 3.4f;
    words[3].end_s = 3.8f;
    snprintf(words[4].text, sizeof(words[4].text), " Tail");
    words[4].start_s = 5.6f;
    words[4].end_s = 5.9f;

    int count = ascolto_live_assign_words(&turns, ASCOLTO_CHANNEL_SYS, &window, words, 5, out, 4);
    CHECK(count == 2);
    CHECK(out[0].ordinal == 1 && !strcmp(out[0].text, "Lead One Gap"));
    CHECK(out[1].ordinal == 2 && !strcmp(out[1].text, "Two Tail"));

    /* A cap bounds the written entries. */
    count = ascolto_live_assign_words(&turns, ASCOLTO_CHANNEL_SYS, &window, words, 5, out, 1);
    CHECK(count == 1 && out[0].ordinal == 1 && !strcmp(out[0].text, "Lead One Gap"));
    CHECK(ascolto_live_assign_words(&turns, ASCOLTO_CHANNEL_SYS, &window, words, 5, out, 0) == 0);
    CHECK(ascolto_live_assign_words(&turns, ASCOLTO_CHANNEL_SYS, &window, NULL, 0, out, 4) == 2);

    /* A considered turn without words stays empty. */
    ascolto_live_turns_reset(&turns);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 0, 2, "en", "One.", NULL) == 1);
    CHECK(ascolto_live_turns_append(&turns, ASCOLTO_CHANNEL_SYS, 2, 4, "en", "Two.", NULL) == 2);
    ascolto_live_window_t second = {0, 4};
    ascolto_stt_word_t only[1];
    memset(only, 0, sizeof(only));
    snprintf(only[0].text, sizeof(only[0].text), " Later");
    only[0].start_s = 2.4f;
    only[0].end_s = 2.8f;
    count = ascolto_live_assign_words(&turns, ASCOLTO_CHANNEL_SYS, &second, only, 1, out, 4);
    CHECK(count == 2);
    CHECK(!out[0].text[0] && !strcmp(out[1].text, "Later"));
}

/* The audio history keeps the channel's own timeline, gaps included. */
static void test_audio_ring(void) {
    ascolto_live_ring_t *ring = ascolto_live_ring_create(8);
    CHECK(ring != NULL);
    CHECK(ascolto_live_ring_create(0) == NULL);
    float chunk[4] = {1, 2, 3, 4};
    float out[8];
    /* Two accepted samples, two dropped: the dropped time is silence, not a
       shift of everything that follows. */
    ascolto_live_ring_append(ring, chunk, 4, 2);
    CHECK(ascolto_live_ring_copy(ring, 0.0, 4.0 / ASCOLTO_SAMPLE_RATE, out, 4) == 4);
    CHECK(out[0] == 1 && out[1] == 2 && out[2] == 0 && out[3] == 0);
    ascolto_live_ring_append(ring, chunk, 4, 4);
    CHECK(ascolto_live_ring_copy(ring, 4.0 / ASCOLTO_SAMPLE_RATE, 8.0 / ASCOLTO_SAMPLE_RATE,
                                 out, 4) == 4);
    CHECK(out[0] == 1 && out[3] == 4);
    /* A read past the end is silence, and so is one older than the ring. */
    CHECK(ascolto_live_ring_copy(ring, 8.0 / ASCOLTO_SAMPLE_RATE, 10.0 / ASCOLTO_SAMPLE_RATE,
                                 out, 2) == 0);
    CHECK(out[0] == 0 && out[1] == 0);
    ascolto_live_ring_silence(ring, 2);
    CHECK(ascolto_live_ring_copy(ring, 6.0 / ASCOLTO_SAMPLE_RATE, 8.0 / ASCOLTO_SAMPLE_RATE,
                                 out, 2) == 2);
    CHECK(out[0] == 0 && out[1] == 0);
    ascolto_live_ring_append(ring, chunk, 4, 4);
    ascolto_live_ring_append(ring, chunk, 4, 4);
    CHECK(ascolto_live_ring_copy(ring, 0.0, 1.0 / ASCOLTO_SAMPLE_RATE, out, 1) == 0);
    /* A single append longer than the ring keeps its last samples. */
    float wide[12] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11};
    ascolto_live_ring_reset(ring);
    ascolto_live_ring_append(ring, wide, 12, 12);
    CHECK(ascolto_live_ring_copy(ring, 4.0 / ASCOLTO_SAMPLE_RATE, 12.0 / ASCOLTO_SAMPLE_RATE,
                                 out, 8) == 8);
    CHECK(out[0] == 4 && out[7] == 11);
    ascolto_live_ring_destroy(ring);
}

int main(void) {
    test_vad_one_turn();
    test_vad_max_turn();
    test_vad_short_blip();
    test_vad_flush();
    test_queue();
    test_sentences();
    test_translate_sentences();
    memset(long_text_buffer, 0, sizeof(long_text_buffer));
    for (int i = 0; i < 33; i++) strcat(long_text_buffer, "Yes. ");
    strcat(long_text_buffer, "Last sentence.");
    test_pipeline();
    test_pipeline_long_text();
    test_pipeline_translation_failure();
    test_worker();
    test_worker_overflow();
    test_vad_gap_keeps_time();
    test_worker_overflow_keeps_time();
    test_turn_store_ids();
    test_turn_store_eviction();
    test_turn_store_truncates_utf8();
    test_turn_store_replace();
    test_turn_store_set_translation();
    test_plan_window();
    test_plan_catchup();
    test_assign_words();
    test_audio_ring();
    printf("Live translation checks: %d\n", checks);
    return 0;
}
