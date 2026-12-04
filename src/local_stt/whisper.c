#include "ascolto/local_stt.h"
#include "whisper.h"
#include <stdio.h>
#include <string.h>
static void *load(const char *path, char *error, size_t cap) {
    struct whisper_context_params p = whisper_context_default_params();
#ifdef __APPLE__
    p.use_gpu = true; p.flash_attn = true;
#else
    p.use_gpu = false;
#endif
    void *ctx = whisper_init_from_file_with_params(path, p);
    if (!ctx) snprintf(error, cap, "Whisper could not load the verified model. Check available memory.");
    return ctx;
}
/* Shared decoding setup: both entry points must keep identical parameters. */
static void full_params(struct whisper_full_params *p, const char *lang, const char *keywords) {
    *p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p->n_threads = 8; p->language = lang && strcmp(lang, "auto") ? lang : "auto";
    p->no_context = true; p->no_timestamps = true; p->print_realtime = false;
    p->print_progress = false; p->print_timestamps = false; p->print_special = false;
    p->greedy.best_of = 1; p->temperature = 0; p->temperature_inc = 0;
    p->initial_prompt = keywords && *keywords ? keywords : NULL;
}
static int collect_text(struct whisper_context *ctx, ascolto_stt_text_t *out, char *error, size_t cap) {
    memset(out, 0, sizeof(*out));
    for (int s = 0; s < whisper_full_n_segments(ctx); ++s) {
        const char *text = whisper_full_get_segment_text(ctx, s);
        if (strlen(out->text) + strlen(text) >= sizeof(out->text)) { snprintf(error, cap, "Whisper result exceeds the transcript limit."); return -1; }
        strcat(out->text, text);
    }
    const char *detected = whisper_lang_str(whisper_full_lang_id(ctx));
    if (detected) snprintf(out->language, sizeof(out->language), "%s", detected);
    return 0;
}
static int transcribe(void *ctx, const float *pcm, int n, const char *lang, const char *keywords,
    ascolto_stt_text_t *out, char *error, size_t cap) {
    struct whisper_full_params p; full_params(&p, lang, keywords);
    if (whisper_full(ctx, p, pcm, n)) { snprintf(error, cap, "Whisper transcription failed."); return -1; }
    return collect_text(ctx, out, error, cap);
}
/* Append as much of text as fits, never cutting inside a UTF-8 sequence. */
static void append_utf8(char *dst, size_t cap, const char *text) {
    size_t used = strlen(dst), room = cap - 1 - used;
    if (!room) return;
    size_t take = strlen(text);
    if (take > room) { take = room; while (take && ((unsigned char)text[take] & 0xC0) == 0x80) --take; }
    memcpy(dst + used, text, take); dst[used + take] = 0;
}
/* Tokens carry centiseconds; a word starts at a leading space and ends at its last token. */
static void collect_words(struct whisper_context *ctx, ascolto_stt_word_t *words, int words_cap, int *word_count) {
    int count = 0; bool open = false;
    if (words && words_cap > 0) for (int s = 0; s < whisper_full_n_segments(ctx); ++s) {
        for (int t = 0; t < whisper_full_n_tokens(ctx, s); ++t) {
            const whisper_token_data data = whisper_full_get_token_data(ctx, s, t);
            const char *text = whisper_full_get_token_text(ctx, s, t);
            if (data.id >= whisper_token_eot(ctx) || !text || !*text) continue;
            if (count >= words_cap) goto finished;
            const float start = (float)data.t0 / 100.0f, end = (float)data.t1 / 100.0f;
            if (open && text[0] != ' ') {
                ascolto_stt_word_t *word = &words[count - 1];
                if (end > word->end_s) word->end_s = end;
                append_utf8(word->text, sizeof(word->text), text);
                continue;
            }
            ascolto_stt_word_t *word = &words[count++];
            memset(word, 0, sizeof(*word));
            word->start_s = start; word->end_s = end < start ? start : end;
            append_utf8(word->text, sizeof(word->text), text);
            open = true;
        }
    }
finished:
    *word_count = count;
}
static int transcribe_words(void *ctx, const float *pcm, int n, const char *lang, const char *keywords,
    ascolto_stt_text_t *out, ascolto_stt_word_t *words, int words_cap, int *word_count, char *error, size_t cap) {
    struct whisper_full_params p; full_params(&p, lang, keywords);
    p.no_timestamps = false; p.token_timestamps = true; p.split_on_word = true;
    if (whisper_full(ctx, p, pcm, n)) { snprintf(error, cap, "Whisper transcription failed."); return -1; }
    int rc = collect_text(ctx, out, error, cap);
    collect_words(ctx, words, words_cap, word_count);
    return rc;
}
static void destroy(void *ctx) { whisper_free(ctx); }
__attribute__((visibility("default"))) const ascolto_stt_api_t *ascolto_stt_get_api(void) {
    static const ascolto_stt_api_t api = {ASCOLTO_STT_ABI, load, transcribe, destroy,
#ifdef __APPLE__
    "Metal / CPU"
#else
    "CPU"
#endif
    }; return &api;
}
__attribute__((visibility("default"))) const ascolto_stt_words_api_t *ascolto_stt_get_words_api(void) {
    static const ascolto_stt_words_api_t api = {ASCOLTO_STT_WORDS_ABI, transcribe_words}; return &api;
}
