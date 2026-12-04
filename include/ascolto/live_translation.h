#ifndef ASCOLTO_LIVE_TRANSLATION_H
#define ASCOLTO_LIVE_TRANSLATION_H

#include "ascolto/audio_types.h"
#include "ascolto/live_archive.h"
#include "ascolto/local_stt.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* --------------------------------------------------------------------------
 * Streaming turn detector for the live translation path.
 * -------------------------------------------------------------------------- */

typedef struct {
    float energy_threshold_db;
    double min_speech_s;
    double min_silence_s;
    double max_turn_s;
    double pad_s;
} ascolto_live_vad_config_t;

ascolto_live_vad_config_t ascolto_live_vad_default_config(void);

/* The PCM pointer is valid only for the duration of the callback. */
typedef void (*ascolto_live_turn_cb_t)(const float *pcm, int count,
                                       double start_s, double end_s, void *ctx);

typedef struct ascolto_live_vad ascolto_live_vad_t;

ascolto_live_vad_t *ascolto_live_vad_create(const ascolto_live_vad_config_t *config);
void ascolto_live_vad_destroy(ascolto_live_vad_t *vad);
void ascolto_live_vad_reset(ascolto_live_vad_t *vad);
void ascolto_live_vad_feed(ascolto_live_vad_t *vad, const float *pcm, int count,
                           ascolto_live_turn_cb_t callback, void *ctx);
void ascolto_live_vad_flush(ascolto_live_vad_t *vad, ascolto_live_turn_cb_t callback,
                            void *ctx);
/* Lost input still occupies time on the call's timeline. The current turn ends
   at the gap so no caption bridges it, and later times stay absolute. */
void ascolto_live_vad_skip(ascolto_live_vad_t *vad, int64_t samples,
                           ascolto_live_turn_cb_t callback, void *ctx);

/* --------------------------------------------------------------------------
 * Bounded PCM queue. A full queue drops the newest samples and counts them;
 * the canonical capture path is never affected.
 * -------------------------------------------------------------------------- */

typedef struct ascolto_live_queue ascolto_live_queue_t;

ascolto_live_queue_t *ascolto_live_queue_create(int capacity);
void ascolto_live_queue_destroy(ascolto_live_queue_t *queue);
void ascolto_live_queue_reset(ascolto_live_queue_t *queue);
int ascolto_live_queue_push(ascolto_live_queue_t *queue, const float *samples, int count);
int ascolto_live_queue_pop(ascolto_live_queue_t *queue, float *samples, int count);
int ascolto_live_queue_available(const ascolto_live_queue_t *queue);
uint64_t ascolto_live_queue_dropped(const ascolto_live_queue_t *queue);
/* Samples lost after everything still queued: returns the gap once, and only
   when the queue has drained, so the caller can advance its timeline. */
int64_t ascolto_live_queue_take_gap(ascolto_live_queue_t *queue);

/* --------------------------------------------------------------------------
 * Sentence splitting for the translation backend. No boundary is invented:
 * a segment without punctuation stays one segment.
 * -------------------------------------------------------------------------- */

#define ASCOLTO_TRANSLATION_SEGMENT_MAX 512
#define ASCOLTO_TRANSLATION_SEGMENTS_MAX 32

int ascolto_translation_split_sentences(
    const char *text,
    char segments[][ASCOLTO_TRANSLATION_SEGMENT_MAX],
    int max_segments);

/* Same split, plus the unwritten remainder: a caller that stops at max_segments
 * can consume the rest instead of presenting a partial translation. `rest` is
 * NULL when the whole text was returned. */
int ascolto_translation_split_sentences_ex(
    const char *text,
    char segments[][ASCOLTO_TRANSLATION_SEGMENT_MAX],
    int max_segments,
    const char **rest);

/* --------------------------------------------------------------------------
 * Turn -> ASR -> sentence split -> translation. The caller supplies the
 * backends; the pipeline owns no model, process or file.
 * -------------------------------------------------------------------------- */

typedef int (*ascolto_live_transcribe_cb_t)(
    void *ctx, const float *pcm, int count,
    char *text, size_t text_cap, char *language, size_t language_cap);

typedef int (*ascolto_live_translate_cb_t)(
    void *ctx, const char *text, const char *source_language,
    char *translated, size_t translated_cap, char *error, size_t error_cap);

typedef void (*ascolto_live_caption_cb_t)(
    void *ctx, double start_s, double end_s,
    const char *source_text, const char *translated_text,
    const char *language, bool translated);

/* Splits the text into sentences, translates each one and joins them with a
 * space. Returns 0 only when every sentence translated and the result is not
 * empty; a single failed or empty part leaves out empty (all-or-nothing). */
int ascolto_live_translate_sentences(ascolto_live_translate_cb_t translate, void *ctx,
                                     const char *text, const char *source_language,
                                     char *out, size_t out_cap);

typedef struct ascolto_live_pipeline ascolto_live_pipeline_t;

ascolto_live_pipeline_t *ascolto_live_pipeline_create(
    const ascolto_live_vad_config_t *config,
    ascolto_live_transcribe_cb_t transcribe,
    ascolto_live_translate_cb_t translate,
    ascolto_live_caption_cb_t caption,
    void *ctx);
void ascolto_live_pipeline_destroy(ascolto_live_pipeline_t *pipeline);
void ascolto_live_pipeline_feed(ascolto_live_pipeline_t *pipeline,
                                const float *pcm, int count);
void ascolto_live_pipeline_flush(ascolto_live_pipeline_t *pipeline);
void ascolto_live_pipeline_skip(ascolto_live_pipeline_t *pipeline, int64_t samples);

/* --------------------------------------------------------------------------
 * Bounded live turn store. It replaces the flat caption buffer: every turn has
 * a stable ID (channel + ordinal), its range on the recording timeline, its
 * text and a state. Ordinals start at 1 per channel, are never reused inside a
 * session and are unaffected by eviction, so a caller can address a turn to
 * replace its text in place. Paths and labels are the renderer's business: the
 * "mm:ss" label is derived from start_s when the turn is shown.
 * -------------------------------------------------------------------------- */

#define ASCOLTO_LIVE_TURN_TEXT_MAX 1024
#define ASCOLTO_LIVE_TURN_LANGUAGE_MAX 16
#define ASCOLTO_LIVE_TURNS_MAX 48

typedef enum {
    ASCOLTO_LIVE_TURN_DRAFT = 0,
    ASCOLTO_LIVE_TURN_REFINED = 1
} ascolto_live_turn_state_t;

typedef enum {
    ASCOLTO_LIVE_TRANSLATION_OFF,
    ASCOLTO_LIVE_TRANSLATION_WAITING,
    ASCOLTO_LIVE_TRANSLATION_IN_FLIGHT,
    ASCOLTO_LIVE_TRANSLATION_FINISHED
} ascolto_live_translation_state_t;

typedef struct {
    ascolto_channel_t channel;
    uint32_t ordinal;
    double start_s;
    double end_s;
    ascolto_live_turn_state_t state;
    /* The text can no longer change: the window has passed its start, the
       session ended, or no refiner is configured. */
    bool settled;
    /* The runtime already appended this turn to the live Markdown. */
    bool exported;
    int64_t archive_segment;
    double recording_offset_s;
    uint64_t translation_epoch;
    ascolto_live_translation_state_t translation_state;
    char language[ASCOLTO_LIVE_TURN_LANGUAGE_MAX];
    char text[ASCOLTO_LIVE_TURN_TEXT_MAX];
    char translation[ASCOLTO_LIVE_TURN_TEXT_MAX];
    bool translated;
} ascolto_live_turn_t;

typedef struct {
    ascolto_live_turn_t turns[ASCOLTO_LIVE_TURNS_MAX];
    int count;
    /* Next ordinal per channel; 0 means the next append gets 1. */
    uint32_t next_ordinal[2];
    uint64_t revision;
    uint64_t archive_revision;
    bool write_failed;
    char archive_path[1024];
} ascolto_live_turns_t;

void ascolto_live_turns_reset(ascolto_live_turns_t *turns);

/* Appends a whole turn and returns its ordinal, or 0 for an empty text. A full
 * store evicts the oldest turn whole; the insertion order is kept. Text and
 * translation are truncated at a UTF-8 boundary: half a character makes the
 * panel decode nothing at all. `translation` may be NULL or empty; `translated`
 * only becomes true for a non-empty translation. */
uint32_t ascolto_live_turns_append(ascolto_live_turns_t *turns, ascolto_channel_t channel,
                                   double start_s, double end_s, const char *language,
                                   const char *text, const char *translation);

/* The live turn with that ID, or NULL once it has been evicted. */
ascolto_live_turn_t *ascolto_live_turns_find(ascolto_live_turns_t *turns,
                                             ascolto_channel_t channel, uint32_t ordinal);

/* Refines a turn in place: the text is trimmed and cut at a UTF-8 boundary,
 * and the turn becomes REFINED. A changed text drops the stale translation so
 * it is redone later; an unchanged text keeps it. Empty or missing turns, or
 * a turn already gone, change nothing and return false. */
bool ascolto_live_turns_replace(ascolto_live_turns_t *turns, ascolto_channel_t channel,
                                uint32_t ordinal, const char *text);

/* Stores a completed translation only if the turn still has the `source` text
 * that was translated; a newer refinement may have changed it meanwhile. A
 * failed request leaves the turn untouched, so an earlier translation is not
 * lost. Returns true when the turn now carries the translation. */
bool ascolto_live_turns_set_translation(ascolto_live_turns_t *turns, ascolto_channel_t channel,
                                        uint32_t ordinal, const char *source,
                                        const char *translation, bool ok);

/* --------------------------------------------------------------------------
 * Refinement window: which turns are re-transcribed together, and which of the
 * new words belong to which turn.
 * -------------------------------------------------------------------------- */

typedef struct { double start_s, end_s; } ascolto_live_window_t;

/* Plans the refinement window ending at the given turn of `channel`.
   start = start_s of the earliest turn of that channel with start_s >= end_s - max_s
   and start_s >= final_before_s; if none qualifies (single turn longer than max_s),
   start = max(end - max_s, final_before_s) clipped to that turn. Returns false if the
   turn is not found. */
bool ascolto_live_plan_window(const ascolto_live_turns_t *turns, ascolto_channel_t channel,
                              uint32_t ordinal, double max_s, double final_before_s,
                              ascolto_live_window_t *out);

/* Plans the next catch-up window for the refinement queue. `attempted_through`
   is the highest ordinal of the channel covered by a completed attempt, so the
   first turn after it is the earliest one still to re-decode. A backlog longer
   than max_s returns a contiguous catch-up window starting at that turn and
   `last_ordinal` names the last turn the window covers; otherwise the window
   ends at the newest turn and slides back at most max_s, never past the final
   watermark and never later than the first unattempted turn. Returns false when
   there is nothing left to attempt. */
bool ascolto_live_plan_catchup(const ascolto_live_turns_t *turns, ascolto_channel_t channel,
                               uint32_t attempted_through, double max_s, double final_before_s,
                               ascolto_live_window_t *out, uint32_t *last_ordinal);

typedef struct {
    uint32_t ordinal;
    char text[ASCOLTO_LIVE_TURN_TEXT_MAX];
} ascolto_live_turn_text_t;

/* words have times relative to window->start_s. Considers turns of `channel` with
   start_s >= window->start_s and end_s <= window->end_s + 0.001, in timeline order.
   A word belongs to the turn whose range [turn.start_s, next considered turn.start_s)
   contains its midpoint (window start + (w.start_s + w.end_s)/2); words before the first
   considered turn go to the first; words after the last go to the last.
   Concatenates the word texts as-is (whisper words carry their leading space), trims
   leading/trailing whitespace. Writes one entry per considered turn (empty text if no
   words) into out (up to cap), returns the count. */
int ascolto_live_assign_words(const ascolto_live_turns_t *turns, ascolto_channel_t channel,
                              const ascolto_live_window_t *window,
                              const ascolto_stt_word_t *words, int word_count,
                              ascolto_live_turn_text_t *out, int cap);

/* --------------------------------------------------------------------------
 * Refinement tier. A stronger model re-decodes the recent audio of one channel
 * and its words replace the drafts of the turns the window covers. The model is
 * injected, so the runtime never owns or loads it and tests can fake it.
 * -------------------------------------------------------------------------- */

/* The window never reaches further back than this on one channel. */
#define ASCOLTO_LIVE_REFINE_WINDOW_S 30.0
#define ASCOLTO_LIVE_REFINE_WORDS_MAX 256

/* Per-channel audio history for refinement, indexed by the samples OFFERED to
 * the channel. Its time therefore always matches the captions' timeline: input
 * the live queue dropped is kept as silence. Not thread-safe: the caller
 * serializes append and copy itself. */
#define ASCOLTO_LIVE_RING_SECONDS 60.0

typedef struct ascolto_live_ring ascolto_live_ring_t;

ascolto_live_ring_t *ascolto_live_ring_create(int64_t capacity);
void ascolto_live_ring_destroy(ascolto_live_ring_t *ring);
void ascolto_live_ring_reset(ascolto_live_ring_t *ring);
/* `accepted` of the `count` offered samples are kept; the rest is stored as
   silence, because dropped input still occupies its time. */
void ascolto_live_ring_append(ascolto_live_ring_t *ring, const float *samples, int count,
                              int accepted);
/* Overwrites the most recent `count` samples with silence. */
void ascolto_live_ring_silence(ascolto_live_ring_t *ring, int count);
/* Copies [start_s, end_s) into out; audio older than the ring or not yet fed is
   silence. Returns how many samples were actually available. */
int ascolto_live_ring_copy(const ascolto_live_ring_t *ring, double start_s, double end_s,
                           float *out, int cap);
typedef struct {
    /* Decodes `count` samples starting at window_start_s (runtime timeline).
       Fills text/language and words with times relative to the window start.
       Returns 0 on success, <0 on failure. Called on the refinement thread only. */
    int (*refine)(void *ctx, const float *pcm, int count, double window_start_s,
                  const char *language, const char *prompt,
                  ascolto_stt_text_t *out, ascolto_stt_word_t *words, int words_cap,
                  int *word_count);
    void *ctx;
    /* Recorded in JSONL, e.g. "whisper-turbo-q5". The runtime keeps the pointer,
       so it must outlive the session. */
    const char *model;
} ascolto_live_refiner_t;


/* --------------------------------------------------------------------------
 * Bounded worker. The producer never blocks: overflow is counted and the
 * canonical capture path is untouched. stop() drains queued PCM and flushes
 * the final turn before joining.
 * -------------------------------------------------------------------------- */

typedef struct ascolto_live_worker ascolto_live_worker_t;

ascolto_live_worker_t *ascolto_live_worker_create(
    const ascolto_live_vad_config_t *config,
    int queue_capacity,
    ascolto_live_transcribe_cb_t transcribe,
    ascolto_live_translate_cb_t translate,
    ascolto_live_caption_cb_t caption,
    void *ctx);
int ascolto_live_worker_start(ascolto_live_worker_t *worker);
int ascolto_live_worker_feed(ascolto_live_worker_t *worker, const float *pcm, int count);
void ascolto_live_worker_stop(ascolto_live_worker_t *worker);
uint64_t ascolto_live_worker_dropped(ascolto_live_worker_t *worker);
void ascolto_live_worker_destroy(ascolto_live_worker_t *worker);

#ifdef __cplusplus
}
#endif

#endif
