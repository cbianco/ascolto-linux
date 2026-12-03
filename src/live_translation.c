#define _POSIX_C_SOURCE 200809L
#include "ascolto/live_translation.h"

#include "ascolto/audio_processing.h"

#include <ctype.h>
#include <math.h>
#include <stdio.h>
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

/* A byte cut that would split a UTF-8 sequence moves back to its first byte,
 * and forward again when that leaves nothing to copy. */
static const char *utf8_back(const char *position, const char *start) {
    while (position > start && ((unsigned char)*position & 0xC0) == 0x80) position--;
    return position;
}

static const char *utf8_forward(const char *position) {
    while (((unsigned char)*position & 0xC0) == 0x80) position++;
    return position;
}

int ascolto_translation_split_sentences_ex(
    const char *text,
    char segments[][ASCOLTO_TRANSLATION_SEGMENT_MAX],
    int max_segments,
    const char **rest) {
    if (rest) *rest = NULL;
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
                /* Prefer a word boundary, but never split a character. */
                const char *split = utf8_back(cursor, start);
                while (split > start && !isspace((unsigned char)split[-1])) split--;
                if (split == start) split = utf8_back(cursor, start);
                if (split == start) split = utf8_forward(cursor);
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
    /* Whatever is left is reported, not silently dropped. */
    if (rest && *cursor) *rest = cursor;
    return count;
}

int ascolto_translation_split_sentences(
    const char *text,
    char segments[][ASCOLTO_TRANSLATION_SEGMENT_MAX],
    int max_segments) {
    return ascolto_translation_split_sentences_ex(text, segments, max_segments, NULL);
}

int ascolto_live_translate_sentences(ascolto_live_translate_cb_t translate, void *ctx,
                                     const char *text, const char *source_language,
                                     char *out, size_t out_cap) {
    if (!translate || !text || !out || out_cap == 0) return -1;
    out[0] = '\0';
    char segments[ASCOLTO_TRANSLATION_SEGMENTS_MAX][ASCOLTO_TRANSLATION_SEGMENT_MAX];
    char joined[4096] = {0};
    const char *source = source_language && source_language[0] ? source_language : "auto";
    bool complete = true, any = false;
    const char *remaining = text;
    while (remaining && *remaining && complete) {
        const char *rest = NULL;
        int segment_count = ascolto_translation_split_sentences_ex(
            remaining, segments, ASCOLTO_TRANSLATION_SEGMENTS_MAX, &rest);
        if (segment_count <= 0) { complete = false; break; }
        for (int index = 0; index < segment_count; index++) {
            char part[ASCOLTO_TRANSLATION_SEGMENT_MAX * 2] = {0};
            char error[128] = {0};
            if (translate(ctx, segments[index], source, part, sizeof(part),
                          error, sizeof(error)) != 0 || !part[0]) {
                complete = false;
                break;
            }
            size_t used = strlen(joined);
            size_t add = strlen(part);
            if (used + add + (any || index > 0 ? 1 : 0) >= sizeof(joined)) {
                complete = false;
                break;
            }
            if (any || index > 0) joined[used++] = ' ';
            memcpy(joined + used, part, add + 1);
            any = true;
        }
        if (!rest) break;
        remaining = rest;
    }
    if (!complete || !any) return -1;
    size_t length = strlen(joined);
    if (length + 1 > out_cap) return -1;
    memcpy(out, joined, length + 1);
    return 0;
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

    char translated[4096] = {0};
    const char *source_language = language[0] ? language : "auto";
    /* Long dictation arrives in batches, but every sentence is translated:
       stopping at the array bound would publish a partial translation as whole. */
    bool complete = ascolto_live_translate_sentences(
        pipeline->translate, pipeline->ctx, text, source_language,
        translated, sizeof(translated)) == 0;
    /* With translation switched off nothing is translated, but the turn is
       still a caption: the panel shows the original and never loses a turn. */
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

void ascolto_live_translation_summary(const char *path, int *ok, int *unavailable) {
    if (ok) *ok = 0;
    if (unavailable) *unavailable = 0;
    if (!path || !*path) return;
    FILE *file = fopen(path, "rb");
    if (!file) return;
    char *line = NULL;
    size_t capacity = 0;
    while (getline(&line, &capacity, file) >= 0) {
        if (!strstr(line, "\"event\":\"live_translation\"")) continue;
        if (strstr(line, "\"status\":\"ok\"")) {
            if (ok) (*ok)++;
        } else if (strstr(line, "\"status\":\"unavailable\"")) {
            if (unavailable) (*unavailable)++;
        }
    }
    free(line);
    fclose(file);
}

/* Keeps the store bounded without cutting a multi-byte character: a truncated
 * UTF-8 sequence makes Foundation decode nil and blank the panel. */
static void copy_utf8(char *destination, size_t capacity, const char *text) {
    if (!destination || capacity == 0) return;
    destination[0] = '\0';
    if (!text) return;
    size_t length = strlen(text);
    if (length > capacity - 1) {
        length = capacity - 1;
        while (length > 0 && ((unsigned char)text[length] & 0xC0) == 0x80) length--;
    }
    memcpy(destination, text, length);
    destination[length] = '\0';
}

void ascolto_live_turns_reset(ascolto_live_turns_t *turns) {
    if (!turns) return;
    memset(turns, 0, sizeof(*turns));
}

static int live_turn_channel_index(ascolto_channel_t channel) {
    return channel == ASCOLTO_CHANNEL_MIC ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS;
}

uint32_t ascolto_live_turns_append(ascolto_live_turns_t *turns, ascolto_channel_t channel,
                                   double start_s, double end_s, const char *language,
                                   const char *text, const char *translation) {
    if (!turns || !text || !text[0]) return 0;
    /* A full store drops the oldest turn whole, as the flat buffer always did:
       a cut inside a turn or a character makes the panel unreadable. */
    if (turns->count >= ASCOLTO_LIVE_TURNS_MAX) {
        memmove(&turns->turns[0], &turns->turns[1],
                sizeof(turns->turns[0]) * (size_t)(ASCOLTO_LIVE_TURNS_MAX - 1));
        turns->count = ASCOLTO_LIVE_TURNS_MAX - 1;
    }
    ascolto_live_turn_t *turn = &turns->turns[turns->count++];
    memset(turn, 0, sizeof(*turn));
    int index = live_turn_channel_index(channel);
    turn->channel = (ascolto_channel_t)index;
    turn->ordinal = ++turns->next_ordinal[index];
    turn->start_s = start_s;
    turn->end_s = end_s;
    turn->state = ASCOLTO_LIVE_TURN_DRAFT;
    copy_utf8(turn->language, sizeof(turn->language), language);
    copy_utf8(turn->text, sizeof(turn->text), text);
    if (translation && translation[0]) {
        copy_utf8(turn->translation, sizeof(turn->translation), translation);
        turn->translated = true;
    }
    return turn->ordinal;
}

ascolto_live_turn_t *ascolto_live_turns_find(ascolto_live_turns_t *turns,
                                             ascolto_channel_t channel, uint32_t ordinal) {
    if (!turns || ordinal == 0) return NULL;
    for (int index = 0; index < turns->count; index++) {
        if (turns->turns[index].channel == channel && turns->turns[index].ordinal == ordinal)
            return &turns->turns[index];
    }
    return NULL;
}

bool ascolto_live_turns_replace(ascolto_live_turns_t *turns, ascolto_channel_t channel,
                                uint32_t ordinal, const char *text) {
    ascolto_live_turn_t *turn = ascolto_live_turns_find(turns, channel, ordinal);
    if (!turn || !text) return false;
    const char *start = text;
    while (*start && isspace((unsigned char)*start)) start++;
    const char *end = start + strlen(start);
    while (end > start && isspace((unsigned char)end[-1])) end--;
    if (end == start) return false;

    /* The text is cut at a character boundary, exactly like the store does: a
       half character makes the panel decode nothing at all. */
    char refined[ASCOLTO_LIVE_TURN_TEXT_MAX];
    size_t length = (size_t)(end - start);
    if (length > sizeof(refined) - 1) {
        length = sizeof(refined) - 1;
        while (length > 0 && ((unsigned char)start[length] & 0xC0) == 0x80) length--;
    }
    memcpy(refined, start, length);
    refined[length] = '\0';

    /* Only a real change invalidates the translation; a repeated refinement
       with the same words must not make the panel flicker. */
    if (strcmp(turn->text, refined) != 0) {
        memcpy(turn->text, refined, length + 1);
        turn->translation[0] = '\0';
        turn->translated = false;
    }
    turn->state = ASCOLTO_LIVE_TURN_REFINED;
    return true;
}

bool ascolto_live_turns_set_translation(ascolto_live_turns_t *turns, ascolto_channel_t channel,
                                        uint32_t ordinal, const char *source,
                                        const char *translation, bool ok) {
    ascolto_live_turn_t *turn = ascolto_live_turns_find(turns, channel, ordinal);
    if (!turn || !source || strcmp(turn->text, source) != 0) return false;
    if (!ok || !translation || !translation[0]) return false;
    copy_utf8(turn->translation, sizeof(turn->translation), translation);
    turn->translated = true;
    return true;
}

bool ascolto_live_plan_window(const ascolto_live_turns_t *turns, ascolto_channel_t channel,
                              uint32_t ordinal, double max_s, double final_before_s,
                              ascolto_live_window_t *out) {
    if (!turns || !out || ordinal == 0) return false;
    const ascolto_live_turn_t *last = NULL;
    for (int index = 0; index < turns->count; index++) {
        if (turns->turns[index].channel == channel && turns->turns[index].ordinal == ordinal) {
            last = &turns->turns[index];
            break;
        }
    }
    if (!last) return false;

    double limit = max_s > 0 ? last->end_s - max_s : last->end_s;
    bool found = false;
    double start = 0;
    for (int index = 0; index < turns->count; index++) {
        const ascolto_live_turn_t *turn = &turns->turns[index];
        if (turn->channel != channel) continue;
        if (turn->start_s < limit || turn->start_s < final_before_s) continue;
        if (!found || turn->start_s < start) {
            start = turn->start_s;
            found = true;
        }
    }
    if (!found) {
        /* One turn is longer than the whole window: start inside it instead of
           reaching back past a boundary that does not exist. */
        start = limit > final_before_s ? limit : final_before_s;
        if (start < last->start_s) start = last->start_s;
        if (start > last->end_s) start = last->end_s;
    }
    out->start_s = start;
    out->end_s = last->end_s;
    return true;
}

bool ascolto_live_plan_catchup(const ascolto_live_turns_t *turns, ascolto_channel_t channel,
                               uint32_t attempted_through, double max_s, double final_before_s,
                               ascolto_live_window_t *out, uint32_t *last_ordinal) {
    if (!turns || !out || !last_ordinal) return false;
    const ascolto_live_turn_t *first = NULL, *newest = NULL;
    for (int index = 0; index < turns->count; index++) {
        const ascolto_live_turn_t *turn = &turns->turns[index];
        if (turn->channel != channel) continue;
        if (!newest || turn->ordinal > newest->ordinal) newest = turn;
        if (turn->ordinal > attempted_through && (!first || turn->ordinal < first->ordinal))
            first = turn;
    }
    if (!first || !newest) return false;

    /* Backlog larger than one window: start at the earliest unattempted turn
       and stop at the last whole turn inside max_s, so the next call continues
       exactly where this one ends. */
    if (max_s > 0 && newest->end_s - first->start_s > max_s) {
        double limit = first->start_s + max_s;
        const ascolto_live_turn_t *last = first;
        bool inside = false;
        for (int index = 0; index < turns->count; index++) {
            const ascolto_live_turn_t *turn = &turns->turns[index];
            if (turn->channel != channel || turn->ordinal < first->ordinal) continue;
            if (turn->end_s > limit) continue;
            if (!inside || turn->ordinal > last->ordinal) {
                last = turn;
                inside = true;
            }
        }
        out->start_s = first->start_s;
        out->end_s = inside ? last->end_s : limit;
        *last_ordinal = last->ordinal;
        return true;
    }

    /* Normal sliding window: enough context before the first unattempted turn
       to decode its beginning, but never past the final watermark. */
    double limit = newest->end_s - max_s;
    double minimum = limit > final_before_s ? limit : final_before_s;
    double start = first->start_s;
    for (int index = 0; index < turns->count; index++) {
        const ascolto_live_turn_t *turn = &turns->turns[index];
        if (turn->channel != channel) continue;
        if (turn->start_s >= minimum && turn->start_s < start) start = turn->start_s;
    }
    if (start > first->start_s) start = first->start_s;
    out->start_s = start;
    out->end_s = newest->end_s;
    *last_ordinal = newest->ordinal;
    return true;
}

/* Appends one word to a turn's text without splitting a character and without
   overrunning the buffer. */
static void append_word_text(char *destination, size_t capacity, size_t *used,
                             const char *word) {
    if (!destination || !used || !word || capacity == 0) return;
    size_t length = strlen(word);
    if (*used + length > capacity - 1) {
        if (*used >= capacity - 1) return;
        length = capacity - 1 - *used;
        while (length > 0 && ((unsigned char)word[length] & 0xC0) == 0x80) length--;
    }
    memcpy(destination + *used, word, length);
    *used += length;
    destination[*used] = '\0';
}

/* Trims the surrounding whitespace in place; the words keep their own inner
   spacing. */
static void trim_text(char *text) {
    if (!text) return;
    char *start = text;
    while (*start && isspace((unsigned char)*start)) start++;
    char *end = start + strlen(start);
    while (end > start && isspace((unsigned char)end[-1])) end--;
    size_t length = (size_t)(end - start);
    if (start != text) memmove(text, start, length);
    text[length] = '\0';
}

int ascolto_live_assign_words(const ascolto_live_turns_t *turns, ascolto_channel_t channel,
                              const ascolto_live_window_t *window,
                              const ascolto_stt_word_t *words, int word_count,
                              ascolto_live_turn_text_t *out, int cap) {
    if (!turns || !window || !out || cap <= 0) return 0;

    /* Timeline order, not insertion order: a window's turns are contiguous. */
    const ascolto_live_turn_t *considered[ASCOLTO_LIVE_TURNS_MAX];
    int count = 0;
    for (int index = 0; index < turns->count; index++) {
        const ascolto_live_turn_t *turn = &turns->turns[index];
        if (turn->channel != channel) continue;
        if (turn->start_s < window->start_s) continue;
        if (turn->end_s > window->end_s + 0.001) continue;
        int position = count;
        while (position > 0 && considered[position - 1]->start_s > turn->start_s) {
            considered[position] = considered[position - 1];
            position--;
        }
        considered[position] = turn;
        count++;
    }

    int written = count < cap ? count : cap;
    size_t used[ASCOLTO_LIVE_TURNS_MAX];
    for (int index = 0; index < written; index++) {
        out[index].ordinal = considered[index]->ordinal;
        out[index].text[0] = '\0';
        used[index] = 0;
    }
    if (written == 0) return 0;

    for (int index = 0; index < word_count && words; index++) {
        double midpoint = window->start_s +
            ((double)words[index].start_s + (double)words[index].end_s) * 0.5;
        int target = 0;
        for (int turn = 0; turn < count; turn++) {
            if (midpoint >= considered[turn]->start_s) target = turn;
            else break;
        }
        /* A turn past the cap is not written: its words are dropped rather
           than landing on the wrong turn. */
        if (target >= written) continue;
        append_word_text(out[target].text, sizeof(out[target].text), &used[target],
                         words[index].text);
    }
    for (int index = 0; index < written; index++) trim_text(out[index].text);
    return written;
}

/* --------------------------------------------------------------------------
 * Audio history. Positions are sample counts on the channel's own timeline, so a
 * window can be read back long after the live worker consumed it.
 * -------------------------------------------------------------------------- */

struct ascolto_live_ring {
    float *samples;
    int64_t capacity;
    int64_t written; /* Total samples offered, i.e. the end of the timeline. */
};

ascolto_live_ring_t *ascolto_live_ring_create(int64_t capacity) {
    if (capacity <= 0) return NULL;
    ascolto_live_ring_t *ring = calloc(1, sizeof(*ring));
    if (!ring) return NULL;
    ring->samples = calloc((size_t)capacity, sizeof(float));
    if (!ring->samples) {
        free(ring);
        return NULL;
    }
    ring->capacity = capacity;
    return ring;
}

void ascolto_live_ring_destroy(ascolto_live_ring_t *ring) {
    if (!ring) return;
    free(ring->samples);
    free(ring);
}

void ascolto_live_ring_reset(ascolto_live_ring_t *ring) {
    if (!ring) return;
    memset(ring->samples, 0, (size_t)ring->capacity * sizeof(float));
    ring->written = 0;
}

void ascolto_live_ring_append(ascolto_live_ring_t *ring, const float *samples, int count,
                              int accepted) {
    if (!ring || !samples || count <= 0) return;
    if (accepted < 0) accepted = 0;
    if (accepted > count) accepted = count;
    /* Only the last `capacity` samples can still be read back: past that the
       older positions are about to be overwritten anyway. */
    int first = 0;
    if (count > ring->capacity) first = (int)(count - ring->capacity);
    for (int index = first; index < count; index++) {
        int64_t position = ring->written + index;
        ring->samples[(size_t)(position % ring->capacity)] =
            index < accepted ? samples[index] : 0.0f;
    }
    ring->written += count;
}

void ascolto_live_ring_silence(ascolto_live_ring_t *ring, int count) {
    if (!ring || count <= 0) return;
    if (count > ring->written) count = (int)ring->written;
    for (int index = 0; index < count; index++) {
        int64_t position = ring->written - 1 - index;
        ring->samples[(size_t)(position % ring->capacity)] = 0.0f;
    }
}

int ascolto_live_ring_copy(const ascolto_live_ring_t *ring, double start_s, double end_s,
                           float *out, int cap) {
    if (!ring || !out || cap <= 0) return 0;
    int64_t first = start_s > 0 ? (int64_t)(start_s * ASCOLTO_SAMPLE_RATE + 0.5) : 0;
    int64_t last = end_s > 0 ? (int64_t)(end_s * ASCOLTO_SAMPLE_RATE + 0.5) : 0;
    if (last > ring->written) last = ring->written;
    int64_t oldest = ring->written - ring->capacity;
    if (oldest < 0) oldest = 0;
    int available = 0;
    for (int index = 0; index < cap; index++) {
        int64_t position = first + index;
        if (position >= last || position < oldest) {
            out[index] = 0.0f;
            continue;
        }
        out[index] = ring->samples[(size_t)(position % ring->capacity)];
        available++;
    }
    return available;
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
