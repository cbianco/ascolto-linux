#include "ascolto/live_translation.h"

#include "ascolto/audio_processing.h"

#include <ctype.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

struct ascolto_live_vad {
    ascolto_live_vad_config_t config;
    float frame[ASCOLTO_FRAME_SAMPLES];
    int frame_fill;
    int64_t processed_samples;

    float *history;
    int history_cap;
    int history_len;

    float *turn;
    int turn_len;
    int turn_cap;
    bool in_turn;
    int64_t turn_start_sample;
    int64_t speech_start_sample;
    int64_t last_voiced_sample;
    int silence_samples;
};

struct ascolto_live_queue {
    float *samples;
    int capacity;
    int head;
    int count;
    uint64_t dropped;
    int64_t pending_gap; /* Lost after everything still queued. */
};

ascolto_live_vad_config_t ascolto_live_vad_default_config(void) {
    return (ascolto_live_vad_config_t){-42.0f, 0.25, 0.35, 25.0, 0.12};
}

static int seconds_to_samples(double seconds) {
    if (seconds <= 0) return 0;
    double samples = seconds * ASCOLTO_SAMPLE_RATE;
    return samples > 2000000000.0 ? 2000000000 : (int)(samples + 0.5);
}

ascolto_live_vad_t *ascolto_live_vad_create(const ascolto_live_vad_config_t *config) {
    ascolto_live_vad_t *vad = calloc(1, sizeof(*vad));
    if (!vad) return NULL;
    vad->config = config ? *config : ascolto_live_vad_default_config();
    if (vad->config.min_speech_s < 0) vad->config.min_speech_s = 0;
    if (vad->config.min_silence_s < 0) vad->config.min_silence_s = 0;
    if (vad->config.max_turn_s <= 0) vad->config.max_turn_s = 25.0;
    if (vad->config.pad_s < 0) vad->config.pad_s = 0;
    vad->history_cap = seconds_to_samples(vad->config.pad_s);
    if (vad->history_cap < 1) vad->history_cap = 1;
    vad->history = calloc((size_t)vad->history_cap, sizeof(float));
    vad->turn_cap = seconds_to_samples(vad->config.max_turn_s) +
                    seconds_to_samples(vad->config.min_silence_s) +
                    vad->history_cap + ASCOLTO_FRAME_SAMPLES;
    vad->turn = calloc((size_t)vad->turn_cap, sizeof(float));
    if (!vad->history || !vad->turn) {
        free(vad->history);
        free(vad->turn);
        free(vad);
        return NULL;
    }
    return vad;
}

void ascolto_live_vad_destroy(ascolto_live_vad_t *vad) {
    if (!vad) return;
    free(vad->history);
    free(vad->turn);
    free(vad);
}

void ascolto_live_vad_reset(ascolto_live_vad_t *vad) {
    if (!vad) return;
    vad->frame_fill = 0;
    vad->processed_samples = 0;
    vad->history_len = 0;
    vad->turn_len = 0;
    vad->in_turn = false;
    vad->turn_start_sample = 0;
    vad->speech_start_sample = 0;
    vad->last_voiced_sample = 0;
    vad->silence_samples = 0;
}

static void history_push(ascolto_live_vad_t *vad, const float *samples, int count) {
    if (count >= vad->history_cap) {
        memcpy(vad->history, samples + count - vad->history_cap,
               (size_t)vad->history_cap * sizeof(float));
        vad->history_len = vad->history_cap;
        return;
    }
    int overflow = vad->history_len + count - vad->history_cap;
    if (overflow > 0) {
        memmove(vad->history, vad->history + overflow,
                (size_t)(vad->history_len - overflow) * sizeof(float));
        vad->history_len -= overflow;
    }
    memcpy(vad->history + vad->history_len, samples, (size_t)count * sizeof(float));
    vad->history_len += count;
}

static void turn_append(ascolto_live_vad_t *vad, const float *samples, int count) {
    if (count <= 0) return;
    int available = vad->turn_cap - vad->turn_len;
    if (count > available) count = available;
    memcpy(vad->turn + vad->turn_len, samples, (size_t)count * sizeof(float));
    vad->turn_len += count;
}

static void emit_turn(ascolto_live_vad_t *vad, int64_t end_sample,
                      ascolto_live_turn_cb_t callback, void *ctx) {
    if (!vad->in_turn || !callback) {
        vad->in_turn = false;
        vad->turn_len = 0;
        return;
    }
    int64_t speech = vad->last_voiced_sample - vad->speech_start_sample;
    if (speech >= seconds_to_samples(vad->config.min_speech_s)) {
        if (end_sample > vad->turn_start_sample + vad->turn_len)
            end_sample = vad->turn_start_sample + vad->turn_len;
        if (end_sample <= vad->turn_start_sample) end_sample = vad->last_voiced_sample;
        int count = (int)(end_sample - vad->turn_start_sample);
        if (count > vad->turn_len) count = vad->turn_len;
        if (count > 0) {
            callback(vad->turn, count, (double)vad->turn_start_sample / ASCOLTO_SAMPLE_RATE,
                     (double)end_sample / ASCOLTO_SAMPLE_RATE, ctx);
        }
    }
    vad->in_turn = false;
    vad->turn_len = 0;
    vad->silence_samples = 0;
}

static void process_frame(ascolto_live_vad_t *vad, const float *frame, int count,
                          ascolto_live_turn_cb_t callback, void *ctx) {
    if (count <= 0) return;
    int64_t frame_start = vad->processed_samples;
    int64_t frame_end = frame_start + count;
    float db = ascolto_audio_rms_db(frame, count);
    bool voiced = db >= vad->config.energy_threshold_db;

    if (!vad->in_turn) {
        if (voiced) {
            vad->in_turn = true;
            vad->turn_start_sample = frame_start - vad->history_len;
            if (vad->turn_start_sample < 0) vad->turn_start_sample = 0;
            vad->speech_start_sample = frame_start;
            vad->last_voiced_sample = frame_end;
            vad->silence_samples = 0;
            vad->turn_len = 0;
            turn_append(vad, vad->history, vad->history_len);
            turn_append(vad, frame, count);
        }
    } else {
        turn_append(vad, frame, count);
        if (voiced) {
            vad->last_voiced_sample = frame_end;
            vad->silence_samples = 0;
        } else {
            vad->silence_samples += count;
        }

        int64_t max_samples = seconds_to_samples(vad->config.max_turn_s);
        if (frame_end - vad->turn_start_sample >= max_samples) {
            emit_turn(vad, frame_end, callback, ctx);
            vad->history_len = 0; /* no overlapping pre-roll across a max split */
        } else if (vad->silence_samples >= seconds_to_samples(vad->config.min_silence_s)) {
            int64_t end = vad->last_voiced_sample + seconds_to_samples(vad->config.pad_s);
            emit_turn(vad, end, callback, ctx);
        }
    }

    vad->processed_samples = frame_end;
    history_push(vad, frame, count);
}

void ascolto_live_vad_feed(ascolto_live_vad_t *vad, const float *pcm, int count,
                           ascolto_live_turn_cb_t callback, void *ctx) {
    if (!vad || !pcm || count <= 0) return;
    while (count > 0) {
        int n = ASCOLTO_FRAME_SAMPLES - vad->frame_fill;
        if (n > count) n = count;
        memcpy(vad->frame + vad->frame_fill, pcm, (size_t)n * sizeof(float));
        vad->frame_fill += n;
        pcm += n;
        count -= n;
        if (vad->frame_fill == ASCOLTO_FRAME_SAMPLES) {
            process_frame(vad, vad->frame, vad->frame_fill, callback, ctx);
            vad->frame_fill = 0;
        }
    }
}

void ascolto_live_vad_skip(ascolto_live_vad_t *vad, int64_t samples,
                           ascolto_live_turn_cb_t callback, void *ctx) {
    if (!vad || samples <= 0) return;
    /* Whatever was already captured stays a turn of its own: the gap must not
       be bridged by one caption, and no pre-roll may cross it. */
    if (vad->frame_fill > 0) {
        int count = vad->frame_fill;
        vad->frame_fill = 0;
        process_frame(vad, vad->frame, count, callback, ctx);
    }
    if (vad->in_turn) {
        int64_t end = vad->last_voiced_sample + seconds_to_samples(vad->config.pad_s);
        emit_turn(vad, end, callback, ctx);
    }
    vad->history_len = 0;
    vad->silence_samples = 0;
    vad->processed_samples += samples;
}

void ascolto_live_vad_flush(ascolto_live_vad_t *vad, ascolto_live_turn_cb_t callback,
                            void *ctx) {
    if (!vad) return;
    if (vad->frame_fill > 0) {
        int count = vad->frame_fill;
        vad->frame_fill = 0;
        process_frame(vad, vad->frame, count, callback, ctx);
    }
    if (vad->in_turn) {
        int64_t end = vad->last_voiced_sample + seconds_to_samples(vad->config.pad_s);
        emit_turn(vad, end, callback, ctx);
    }
}

ascolto_live_queue_t *ascolto_live_queue_create(int capacity) {
    if (capacity <= 0) return NULL;
    ascolto_live_queue_t *queue = calloc(1, sizeof(*queue));
    if (!queue) return NULL;
    queue->samples = calloc((size_t)capacity, sizeof(float));
    if (!queue->samples) {
        free(queue);
        return NULL;
    }
    queue->capacity = capacity;
    return queue;
}

void ascolto_live_queue_destroy(ascolto_live_queue_t *queue) {
    if (!queue) return;
    free(queue->samples);
    free(queue);
}

void ascolto_live_queue_reset(ascolto_live_queue_t *queue) {
    if (!queue) return;
    queue->head = 0;
    queue->count = 0;
    queue->dropped = 0;
    queue->pending_gap = 0;
}

int ascolto_live_queue_push(ascolto_live_queue_t *queue, const float *samples, int count) {
    if (!queue || !samples || count <= 0) return 0;
    int free_space = queue->capacity - queue->count;
    if (free_space <= 0) {
        queue->dropped += (uint64_t)count;
        queue->pending_gap += count;
        return 0;
    }
    int accepted = count < free_space ? count : free_space;
    for (int i = 0; i < accepted; i++) {
        int index = (queue->head + queue->count + i) % queue->capacity;
        queue->samples[index] = samples[i];
    }
    queue->count += accepted;
    queue->dropped += (uint64_t)(count - accepted);
    queue->pending_gap += count - accepted;
    return accepted;
}

int ascolto_live_queue_pop(ascolto_live_queue_t *queue, float *samples, int count) {
    if (!queue || !samples || count <= 0) return 0;
    int taken = count < queue->count ? count : queue->count;
    for (int i = 0; i < taken; i++) {
        samples[i] = queue->samples[(queue->head + i) % queue->capacity];
    }
    queue->head = (queue->head + taken) % queue->capacity;
    queue->count -= taken;
    return taken;
}

int ascolto_live_queue_available(const ascolto_live_queue_t *queue) {
    return queue ? queue->count : 0;
}

uint64_t ascolto_live_queue_dropped(const ascolto_live_queue_t *queue) {
    return queue ? queue->dropped : 0;
}

int64_t ascolto_live_queue_take_gap(ascolto_live_queue_t *queue) {
    /* Only once the retained samples have been consumed: the lost input sits
       after them on the call's timeline. */
    if (!queue || queue->count > 0 || queue->pending_gap <= 0) return 0;
    int64_t gap = queue->pending_gap;
    queue->pending_gap = 0;
    return gap;
}

static bool sentence_end(char c) {
    return c == '.' || c == '?' || c == '!';
}

int ascolto_translation_split_sentences(
    const char *text,
    char segments[][ASCOLTO_TRANSLATION_SEGMENT_MAX],
    int max_segments) {
    if (!text || !segments || max_segments <= 0) return 0;
    if (max_segments > ASCOLTO_TRANSLATION_SEGMENTS_MAX)
        max_segments = ASCOLTO_TRANSLATION_SEGMENTS_MAX;

    int count = 0;
    const char *cursor = text;
    while (*cursor && count < max_segments) {
        while (*cursor && isspace((unsigned char)*cursor)) cursor++;
        if (!*cursor) break;

        const char *start = cursor;
        const char *segment_end = NULL;
        while (*cursor) {
            if (sentence_end(*cursor) &&
                (cursor[1] == '\0' || isspace((unsigned char)cursor[1]))) {
                cursor++;
                segment_end = cursor;
                break;
            }
            if ((size_t)(cursor - start) >= ASCOLTO_TRANSLATION_SEGMENT_MAX - 1) {
                const char *split = cursor;
                while (split > start && !isspace((unsigned char)split[-1])) split--;
                if (split == start) split = cursor;
                segment_end = split;
                cursor = split;
                break;
            }
            cursor++;
        }
        if (!segment_end) segment_end = cursor;

        const char *end = segment_end;
        while (end > start && isspace((unsigned char)end[-1])) end--;
        if (end > start) {
            size_t length = (size_t)(end - start);
            if (length >= ASCOLTO_TRANSLATION_SEGMENT_MAX)
                length = ASCOLTO_TRANSLATION_SEGMENT_MAX - 1;
            memcpy(segments[count], start, length);
            segments[count][length] = '\0';
            count++;
        }
        cursor = segment_end;
        while (*cursor && isspace((unsigned char)*cursor)) cursor++;
    }
    return count;
}

struct ascolto_live_pipeline {
    ascolto_live_vad_t *vad;
    ascolto_live_transcribe_cb_t transcribe;
    ascolto_live_translate_cb_t translate;
    ascolto_live_caption_cb_t caption;
    void *ctx;
};

static void pipeline_turn(const float *pcm, int count, double start_s, double end_s, void *ctx) {
    ascolto_live_pipeline_t *pipeline = ctx;
    if (!pipeline || !pipeline->transcribe || !pipeline->translate || !pipeline->caption) return;
    char text[2048] = {0};
    char language[16] = {0};
    if (pipeline->transcribe(pipeline->ctx, pcm, count, text, sizeof(text),
                             language, sizeof(language)) != 0 || !text[0])
        return;

    char segments[ASCOLTO_TRANSLATION_SEGMENTS_MAX][ASCOLTO_TRANSLATION_SEGMENT_MAX];
    int segment_count = ascolto_translation_split_sentences(text, segments,
                                                            ASCOLTO_TRANSLATION_SEGMENTS_MAX);
    if (segment_count == 0) return;

    char translated[4096] = {0};
    bool complete = true;
    const char *source_language = language[0] ? language : "auto";
    for (int i = 0; i < segment_count; i++) {
        char part[ASCOLTO_TRANSLATION_SEGMENT_MAX * 2] = {0};
        char error[128] = {0};
        if (pipeline->translate(pipeline->ctx, segments[i], source_language,
                                part, sizeof(part), error, sizeof(error)) != 0 || !part[0]) {
            complete = false;
            break;
        }
        size_t used = strlen(translated);
        size_t add = strlen(part);
        if (used + add + (i > 0 ? 1 : 0) >= sizeof(translated)) {
            complete = false;
            break;
        }
        if (i > 0) translated[used++] = ' ';
        memcpy(translated + used, part, add + 1);
    }
    if (!complete) translated[0] = '\0';
    pipeline->caption(pipeline->ctx, start_s, end_s, text, translated,
                      source_language, complete);
}

ascolto_live_pipeline_t *ascolto_live_pipeline_create(
    const ascolto_live_vad_config_t *config,
    ascolto_live_transcribe_cb_t transcribe,
    ascolto_live_translate_cb_t translate,
    ascolto_live_caption_cb_t caption,
    void *ctx) {
    if (!transcribe || !translate || !caption) return NULL;
    ascolto_live_pipeline_t *pipeline = calloc(1, sizeof(*pipeline));
    if (!pipeline) return NULL;
    pipeline->vad = ascolto_live_vad_create(config);
    if (!pipeline->vad) {
        free(pipeline);
        return NULL;
    }
    pipeline->transcribe = transcribe;
    pipeline->translate = translate;
    pipeline->caption = caption;
    pipeline->ctx = ctx;
    return pipeline;
}

void ascolto_live_pipeline_destroy(ascolto_live_pipeline_t *pipeline) {
    if (!pipeline) return;
    ascolto_live_vad_destroy(pipeline->vad);
    free(pipeline);
}

void ascolto_live_pipeline_feed(ascolto_live_pipeline_t *pipeline,
                                const float *pcm, int count) {
    if (!pipeline || !pcm || count <= 0) return;
    ascolto_live_vad_feed(pipeline->vad, pcm, count, pipeline_turn, pipeline);
}

void ascolto_live_pipeline_skip(ascolto_live_pipeline_t *pipeline, int64_t samples) {
    if (!pipeline || samples <= 0) return;
    ascolto_live_vad_skip(pipeline->vad, samples, pipeline_turn, pipeline);
}

void ascolto_live_pipeline_flush(ascolto_live_pipeline_t *pipeline) {
    if (!pipeline) return;
    ascolto_live_vad_flush(pipeline->vad, pipeline_turn, pipeline);
}

struct ascolto_live_worker {
    pthread_t thread;
    pthread_mutex_t mutex;
    pthread_cond_t condition;
    ascolto_live_queue_t *queue;
    ascolto_live_pipeline_t *pipeline;
    bool started;
    bool stopping;
};

static void *live_worker_main(void *argument) {
    ascolto_live_worker_t *worker = argument;
    for (;;) {
        float chunk[ASCOLTO_FRAME_SAMPLES];
        pthread_mutex_lock(&worker->mutex);
        while (ascolto_live_queue_available(worker->queue) == 0 && !worker->stopping)
            pthread_cond_wait(&worker->condition, &worker->mutex);
        if (worker->stopping && ascolto_live_queue_available(worker->queue) == 0) {
            pthread_mutex_unlock(&worker->mutex);
            break;
        }
        int count = ascolto_live_queue_pop(worker->queue, chunk, ASCOLTO_FRAME_SAMPLES);
        int64_t gap = ascolto_live_queue_take_gap(worker->queue);
        pthread_mutex_unlock(&worker->mutex);
        if (count > 0) ascolto_live_pipeline_feed(worker->pipeline, chunk, count);
        /* Dropped input keeps its duration so later captions stay on the call's
           timeline instead of sliding earlier. */
        if (gap > 0) ascolto_live_pipeline_skip(worker->pipeline, gap);
    }
    ascolto_live_pipeline_flush(worker->pipeline);
    return NULL;
}

ascolto_live_worker_t *ascolto_live_worker_create(
    const ascolto_live_vad_config_t *config,
    int queue_capacity,
    ascolto_live_transcribe_cb_t transcribe,
    ascolto_live_translate_cb_t translate,
    ascolto_live_caption_cb_t caption,
    void *ctx) {
    ascolto_live_worker_t *worker = calloc(1, sizeof(*worker));
    if (!worker) return NULL;
    worker->queue = ascolto_live_queue_create(queue_capacity);
    worker->pipeline = ascolto_live_pipeline_create(config, transcribe, translate, caption, ctx);
    if (!worker->queue || !worker->pipeline) {
        ascolto_live_queue_destroy(worker->queue);
        ascolto_live_pipeline_destroy(worker->pipeline);
        free(worker);
        return NULL;
    }
    pthread_mutex_init(&worker->mutex, NULL);
    pthread_cond_init(&worker->condition, NULL);
    return worker;
}

int ascolto_live_worker_start(ascolto_live_worker_t *worker) {
    if (!worker) return -1;
    pthread_mutex_lock(&worker->mutex);
    if (worker->started || worker->stopping) {
        pthread_mutex_unlock(&worker->mutex);
        return -1;
    }
    worker->started = true;
    int rc = pthread_create(&worker->thread, NULL, live_worker_main, worker);
    if (rc) {
        worker->started = false;
        pthread_mutex_unlock(&worker->mutex);
        return -1;
    }
    pthread_mutex_unlock(&worker->mutex);
    return 0;
}

int ascolto_live_worker_feed(ascolto_live_worker_t *worker, const float *pcm, int count) {
    if (!worker || !pcm || count <= 0) return 0;
    pthread_mutex_lock(&worker->mutex);
    int accepted = ascolto_live_queue_push(worker->queue, pcm, count);
    if (accepted > 0) pthread_cond_signal(&worker->condition);
    pthread_mutex_unlock(&worker->mutex);
    return accepted;
}

void ascolto_live_worker_stop(ascolto_live_worker_t *worker) {
    if (!worker) return;
    pthread_mutex_lock(&worker->mutex);
    if (!worker->started) {
        pthread_mutex_unlock(&worker->mutex);
        return;
    }
    worker->stopping = true;
    pthread_cond_broadcast(&worker->condition);
    pthread_mutex_unlock(&worker->mutex);
    pthread_join(worker->thread, NULL);
    pthread_mutex_lock(&worker->mutex);
    worker->started = false;
    pthread_mutex_unlock(&worker->mutex);
}

uint64_t ascolto_live_worker_dropped(ascolto_live_worker_t *worker) {
    if (!worker) return 0;
    pthread_mutex_lock(&worker->mutex);
    uint64_t dropped = ascolto_live_queue_dropped(worker->queue);
    pthread_mutex_unlock(&worker->mutex);
    return dropped;
}

void ascolto_live_worker_destroy(ascolto_live_worker_t *worker) {
    if (!worker) return;
    ascolto_live_worker_stop(worker);
    ascolto_live_queue_destroy(worker->queue);
    ascolto_live_pipeline_destroy(worker->pipeline);
    pthread_cond_destroy(&worker->condition);
    pthread_mutex_destroy(&worker->mutex);
    free(worker);
}
