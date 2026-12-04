#include "ascolto/capture_buffer.h"

#include <stdlib.h>
#include <string.h>
#include <limits.h>

/* Pause intervals stay bounded: consumed ones are pruned on every pop, and a
   full table coalesces into the last interval instead of losing a boundary. */
#define ASCOLTO_CAPTURE_PAUSE_MARKS 32

struct ascolto_capture_buffer_s {
    float* samples[2];
    int capacity;
    int64_t read_sample;
    int64_t write_sample[2];
    int64_t dropped_samples;
    int64_t pending_gap_samples;
    int64_t padded_samples[2];
    int64_t pause_start[ASCOLTO_CAPTURE_PAUSE_MARKS];
    int64_t pause_end[ASCOLTO_CAPTURE_PAUSE_MARKS];
    int pause_marks;
    int64_t paused_samples;
    bool paused;
};

ascolto_capture_buffer_t* ascolto_capture_buffer_create(int capacity) {
    if (capacity < 320 || capacity % 320 != 0) return NULL;
    ascolto_capture_buffer_t* b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    b->capacity = capacity;
    b->samples[0] = calloc((size_t)capacity, sizeof(float));
    b->samples[1] = calloc((size_t)capacity, sizeof(float));
    if (!b->samples[0] || !b->samples[1]) { ascolto_capture_buffer_free(b); return NULL; }
    return b;
}

void ascolto_capture_buffer_free(ascolto_capture_buffer_t* b) {
    if (!b) return;
    free(b->samples[0]); free(b->samples[1]); free(b);
}

void ascolto_capture_buffer_reset(ascolto_capture_buffer_t* b) {
    if (!b) return;
    b->read_sample = b->write_sample[0] = b->write_sample[1] = 0;
    b->dropped_samples = 0;
    b->pending_gap_samples = 0;
    b->padded_samples[0] = b->padded_samples[1] = 0;
    b->pause_marks = 0;
    b->paused_samples = 0;
    b->paused = false;
    memset(b->samples[0], 0, (size_t)b->capacity * sizeof(float));
    memset(b->samples[1], 0, (size_t)b->capacity * sizeof(float));
}

/* Drop intervals the reader has left behind, so the table only holds silence
   that still has to be delivered. */
static void prune_pauses(ascolto_capture_buffer_t* b) {
    int kept = 0;
    for (int i = 0; i < b->pause_marks; i++) {
        if (b->pause_end[i] <= b->read_sample) continue;
        b->pause_start[kept] = b->pause_start[i];
        b->pause_end[kept] = b->pause_end[i];
        kept++;
    }
    b->pause_marks = kept;
}

void ascolto_capture_buffer_set_paused(ascolto_capture_buffer_t* b, bool paused) {
    if (!b || b->paused == paused) return;
    prune_pauses(b);
    /* Both channels must switch at one position, so the boundary is the newest
       sample any producer has queued, never below the reader. */
    int64_t boundary = b->write_sample[0] > b->write_sample[1] ? b->write_sample[0] : b->write_sample[1];
    if (boundary < b->read_sample) boundary = b->read_sample;
    if (paused) {
        if (b->pause_marks == ASCOLTO_CAPTURE_PAUSE_MARKS) {
            /* Reopening the last interval over-silences rather than leaking audio. */
            b->pause_end[b->pause_marks - 1] = INT64_MAX;
        } else {
            b->pause_start[b->pause_marks] = boundary;
            b->pause_end[b->pause_marks] = INT64_MAX;
            b->pause_marks++;
        }
    } else if (b->pause_marks > 0) {
        b->pause_end[b->pause_marks - 1] = boundary;
    }
    b->paused = paused;
}

bool ascolto_capture_buffer_paused(const ascolto_capture_buffer_t* b) {
    return b && b->paused;
}

int64_t ascolto_capture_buffer_paused_samples(const ascolto_capture_buffer_t* b) {
    return b ? b->paused_samples : 0;
}

/* Silence one delivered block on both channels, exactly where the timeline says
   the call was paused. */
static void apply_pauses(ascolto_capture_buffer_t* b, float* mic, float* sys, int count) {
    int64_t block_end = b->read_sample + count;
    for (int i = 0; i < b->pause_marks; i++) {
        int64_t from = b->pause_start[i] > b->read_sample ? b->pause_start[i] : b->read_sample;
        int64_t to = b->pause_end[i] < block_end ? b->pause_end[i] : block_end;
        for (int64_t p = from; p < to; p++) {
            mic[p - b->read_sample] = 0;
            sys[p - b->read_sample] = 0;
            b->paused_samples++;
        }
    }
}

void ascolto_capture_buffer_push(ascolto_capture_buffer_t* b, ascolto_channel_t ch,
                                 const float* samples, int count, int64_t start) {
    if (!b || ch < 0 || ch > 1 || !samples || count <= 0) return;
    if (start < 0) start = b->write_sample[ch];
    /* Ignore sub-sample timestamp rounding at callback boundaries. */
    if (llabs(start - b->write_sample[ch]) <= 2) start = b->write_sample[ch];
    int64_t end = start + count;
    if (end > b->read_sample + b->capacity) {
        int64_t next = ((end - b->capacity + 319) / 320) * 320;
        b->dropped_samples += next - b->read_sample;
        b->pending_gap_samples += next - b->read_sample;
        b->read_sample = next; /* Advance BOTH channels together on overload. */
    }
    int64_t write = b->write_sample[ch];
    if (write < b->read_sample) write = b->read_sample;
    for (int64_t p = write; p < start; p++) {
        b->samples[ch][p % b->capacity] = 0;
        b->padded_samples[ch]++;
    }
    if (write < start) write = start;
    for (int64_t p = write; p < end; p++) {
        b->samples[ch][p % b->capacity] = samples[p - start];
    }
    if (end > b->write_sample[ch]) b->write_sample[ch] = end;
}

int ascolto_capture_buffer_available(const ascolto_capture_buffer_t* b, ascolto_channel_t ch) {
    if (!b || ch < 0 || ch > 1) return 0;
    int64_t n = b->write_sample[ch] - b->read_sample;
    n = b->pending_gap_samples + (n > 0 ? n : 0);
    return n > INT_MAX ? INT_MAX : (int)n;
}

int ascolto_capture_buffer_pop(ascolto_capture_buffer_t* b, float* mic, float* sys,
                               int count, bool pad_missing) {
    if (!b || !mic || !sys || count <= 0) return 0;
    prune_pauses(b);
    /* Preserve discarded time before delivering retained audio. The producer has
       already advanced read_sample; consuming this gap must not advance it twice. */
    if (b->pending_gap_samples > 0) {
        if (count > b->pending_gap_samples) count = (int)b->pending_gap_samples;
        memset(mic, 0, (size_t)count * sizeof(float));
        memset(sys, 0, (size_t)count * sizeof(float));
        b->pending_gap_samples -= count;
        b->padded_samples[0] += count;
        b->padded_samples[1] += count;
        return count;
    }
    int m = ascolto_capture_buffer_available(b, ASCOLTO_CHANNEL_MIC);
    int s = ascolto_capture_buffer_available(b, ASCOLTO_CHANNEL_SYS);
    int available = pad_missing ? (m > s ? m : s) : (m < s ? m : s);
    if (!pad_missing && available < count) return 0;
    if (count > available) count = available;
    for (int i = 0; i < count; i++) {
        int64_t p = b->read_sample + i;
        mic[i] = (p < b->write_sample[0]) ? b->samples[0][p % b->capacity] : 0;
        sys[i] = (p < b->write_sample[1]) ? b->samples[1][p % b->capacity] : 0;
        if (p >= b->write_sample[0]) b->padded_samples[0]++;
        if (p >= b->write_sample[1]) b->padded_samples[1]++;
    }
    apply_pauses(b, mic, sys, count);
    b->read_sample += count;
    return count;
}

int64_t ascolto_capture_buffer_dropped(const ascolto_capture_buffer_t* b) {
    return b ? b->dropped_samples : 0;
}

int64_t ascolto_capture_buffer_padded(const ascolto_capture_buffer_t* b, ascolto_channel_t ch) {
    return b && ch >= 0 && ch <= 1 ? b->padded_samples[ch] : 0;
}
