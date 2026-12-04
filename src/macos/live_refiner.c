#include "live_refiner.h"

#include <stdlib.h>
#include <string.h>

struct ascolto_live_refiner_context {
    ascolto_live_refiner_t interface;
    ascolto_local_models_t *models;
    ascolto_local_stt_t session;
    bool loaded, failed; /* sticky: a model that failed once is not reloaded */
};

/* Runs on the refinement thread, so the first call also does the lazy load:
 * the live session start never waits for Whisper. */
static int refine_audio(void *context, const float *pcm, int count, double window_start_s,
                        const char *language, const char *prompt,
                        ascolto_stt_text_t *out, ascolto_stt_word_t *words, int words_cap,
                        int *word_count) {
    struct ascolto_live_refiner_context *self = context;
    (void)window_start_s;
    if (!self || self->failed || !self->models) return -1;
    if (!self->loaded) {
        char error[256] = {0};
        if (ascolto_local_stt_open_private(self->models, &self->session,
                                           ASCOLTO_LIVE_REFINER_MODEL, error, sizeof(error)) ||
            !ascolto_local_stt_has_words(&self->session)) {
            if (self->session.private_session)
                ascolto_local_stt_close_private(self->models, &self->session);
            self->failed = true;
            return -1;
        }
        self->loaded = true;
    }
    return ascolto_local_stt_transcribe_words(self->models, &self->session, pcm, count,
                                              language ? language : "auto", prompt, out, words,
                                              words_cap, word_count);
}

ascolto_live_refiner_context_t *ascolto_live_refiner_create(ascolto_local_models_t *models) {
    if (!models) return NULL;
    struct ascolto_live_refiner_context *context = calloc(1, sizeof(*context));
    if (!context) return NULL;
    context->models = models;
    context->interface.refine = refine_audio;
    context->interface.ctx = context;
    context->interface.model = ASCOLTO_LIVE_REFINER_MODEL;
    return context;
}

void ascolto_live_refiner_destroy(ascolto_live_refiner_context_t *context) {
    if (!context) return;
    if (context->loaded) ascolto_local_stt_close_private(context->models, &context->session);
    free(context);
}

const ascolto_live_refiner_t *ascolto_live_refiner_interface(
    const ascolto_live_refiner_context_t *context) {
    return context ? &context->interface : NULL;
}
