#include "ascolto/local_stt.h"
#include "cohere_asr.h"
#include <stdio.h>
#include <stdlib.h>

static void *load(const char *directory, char *error, size_t cap) {
    cohere_ctx *ctx = cohere_load(directory, 0);
    if (!ctx)
        snprintf(error, cap, "Cohere could not load the verified model on %s.", cohere_backend());
    return ctx;
}

static int transcribe(void *ctx, const float *pcm, int samples, const char *language,
                      const char *keywords, ascolto_stt_text_t *out, char *error, size_t cap) {
    (void)keywords; /* The verbatim decoder accepts only a language hint. */
    *out = (ascolto_stt_text_t){0};
    cohere_options options = {.language = language && *language ? language : NULL};
    if (cohere_language_id(options.language) < 0) {
        snprintf(error, cap, "Cohere does not support this language hint.");
        return -1;
    }
    char *text = samples > 0 ? cohere_transcribe(ctx, pcm, (size_t)samples, &options, NULL) : NULL;
    if (!text) {
        snprintf(error, cap, "Cohere transcription failed.");
        return -1;
    }
    size_t length = strlen(text);
    if (length >= sizeof(out->text)) {
        free(text);
        snprintf(error, cap, "Cohere result exceeds the transcript limit.");
        return -1;
    }
    memcpy(out->text, text, length + 1);
    free(text);
    if (options.language && strcmp(options.language, "auto"))
        snprintf(out->language, sizeof(out->language), "%s", options.language);
    return 0;
}

static void destroy(void *ctx) { cohere_free(ctx); }

__attribute__((visibility("default"))) const ascolto_stt_api_t *ascolto_stt_get_api(void) {
#ifdef __APPLE__
    static const char backend[] = "Metal";
#else
    static const char backend[] = "OpenBLAS";
#endif
    static const ascolto_stt_api_t api = {ASCOLTO_STT_ABI, load, transcribe, destroy, backend};
    return &api;
}
