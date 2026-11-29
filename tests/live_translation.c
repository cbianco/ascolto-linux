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

/* A full panel drops whole turns, in valid UTF-8, keeping the newest ones. */
static void test_panel_text_keeps_whole_turns(void) {
    char buffer[256] = {0};
    size_t used = 0;
    for (int i = 0; i < 40; i++) {
        char block[128];
        snprintf(block, sizeof(block), "[00:%02d] Altri · it\nSeduta è finita 🎙️ %d\n→ Riunione è chiusa %d\n\n",
                 i, i, i);
        ascolto_live_text_append(buffer, sizeof(buffer), &used, block);
        CHECK(used == strlen(buffer) && used < sizeof(buffer));
        CHECK(valid_utf8(buffer));
        CHECK(used == 0 || buffer[0] == '[');
    }
    /* The newest turn survives; the oldest were dropped whole. */
    CHECK(strstr(buffer, "Riunione è chiusa 39"));
    CHECK(!strstr(buffer, "[00:00]"));
    /* Longest single turn that cannot fit on its own is cut at a character. */
    char big[512];
    memset(big, 0, sizeof(big));
    for (int i = 0; i < 200; i++) strcat(big, "è");
    char small[64] = {0};
    size_t small_used = 0;
    ascolto_live_text_append(small, sizeof(small), &small_used, big);
    CHECK(small_used < sizeof(small) && valid_utf8(small));
    CHECK(small_used % 2 == 0);
}

int main(void) {
    test_vad_one_turn();
    test_vad_max_turn();
    test_vad_short_blip();
    test_vad_flush();
    test_queue();
    test_sentences();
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
    test_panel_text_keeps_whole_turns();
    printf("Live translation checks: %d\n", checks);
    return 0;
}
