#ifndef ASCOLTO_LOCAL_STT_H
#define ASCOLTO_LOCAL_STT_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#ifdef __cplusplus
extern "C" {
#endif
#define ASCOLTO_LOCAL_MODEL_COUNT 8
#define ASCOLTO_STT_ABI 1
/* UI grouping only: package identities, downloads and saved choices stay separate. */
static inline int ascolto_nemotron_bits(const char *id) {
    if (!id) return 0;
    if (!strcmp(id, "nemotron-3.5-q8")) return 8;
    if (!strcmp(id, "nemotron-3.5-bf16-ssd")) return 16;
    return 0;
}
static inline const char *ascolto_nemotron_id(int bits) {
    return bits == 8 ? "nemotron-3.5-q8" :
           bits == 16 ? "nemotron-3.5-bf16-ssd" : "";
}
/* Each adapter exports only this versioned C entry point. No ggml symbol crosses it. */
typedef struct { char text[2048]; char language[16]; } ascolto_stt_text_t;
typedef struct {
    unsigned abi;
    void *(*load)(const char *path, char *error, size_t cap);
    int (*transcribe)(void *, const float *, int, const char *, const char *, ascolto_stt_text_t *, char *, size_t);
    void (*destroy)(void *);
    const char *backend;
} ascolto_stt_api_t;
typedef const ascolto_stt_api_t *(*ascolto_stt_entry_t)(void);
/* Optional word-level timings, relative to the start of the PCM passed in. text is
 * UTF-8 with its leading space as the decoder emits it, truncated at a boundary. */
typedef struct { float start_s, end_s; char text[48]; } ascolto_stt_word_t;
#define ASCOLTO_STT_WORDS_ABI 1
/* Optional versioned entry point: adapters that cannot time words omit it. */
typedef struct {
    unsigned abi;
    int (*transcribe_words)(void *ctx, const float *pcm, int n, const char *language, const char *prompt,
        ascolto_stt_text_t *out, ascolto_stt_word_t *words, int words_cap, int *word_count, char *error, size_t cap);
} ascolto_stt_words_api_t;
typedef const ascolto_stt_words_api_t *(*ascolto_stt_words_entry_t)(void);
typedef enum { ASCOLTO_MODEL_INCLUDED, ASCOLTO_MODEL_MISSING, ASCOLTO_MODEL_CHECKING,
    ASCOLTO_MODEL_DOWNLOADING, ASCOLTO_MODEL_VERIFYING, ASCOLTO_MODEL_READY,
    ASCOLTO_MODEL_ERROR, ASCOLTO_MODEL_UNSUPPORTED } ascolto_model_state_t;
typedef struct {
    char id[40], name[80], description[160], hint[64];
    ascolto_model_state_t state;
    uint64_t bytes, transferred;
    bool selected, active;
    char message[256];
} ascolto_model_snapshot_t;
typedef struct {
    ascolto_model_snapshot_t models[ASCOLTO_LOCAL_MODEL_COUNT];
    uint64_t available_bytes, revision;
    char selected[40], active[40], loading[40], error[256];
} ascolto_local_models_snapshot_t;
typedef struct ascolto_local_models ascolto_local_models_t;
typedef struct { void *library, *context; const ascolto_stt_api_t *api; char id[40];
    const ascolto_stt_words_api_t *words;
    /* A private session never claims the manager's active slot and reports
       failures only to its caller (live refinement runs beside a job). */
    bool private_session; } ascolto_local_stt_t;
ascolto_local_models_t *ascolto_local_models_create(const char *config_path);
/* Verify one installed package for offline use without opening settings, creating
 * directories or running download recovery. Returns NULL when unavailable. */
ascolto_local_models_t *ascolto_local_models_open_installed(const char *config_path, const char *id);
void ascolto_local_models_destroy(ascolto_local_models_t *);
void ascolto_local_models_snapshot(ascolto_local_models_t *, ascolto_local_models_snapshot_t *);
/* Call mutations on a background action queue. Download owns its own worker. */
int ascolto_local_models_download(ascolto_local_models_t *, const char *id);
void ascolto_local_models_cancel(ascolto_local_models_t *, const char *id);
int ascolto_local_models_select(ascolto_local_models_t *, const char *id);
int ascolto_local_models_remove(ascolto_local_models_t *, const char *id);
/* Session load reopens/checks every artifact. Unchanged process-local verified
 * identities reuse SHA-256 results; changed identities are hashed again. */
int ascolto_local_stt_begin(ascolto_local_models_t *, ascolto_local_stt_t *);
/* Load a frozen job choice without changing the saved next-session selection.
 * The caller owns one session until end; consecutive same-model jobs may reuse
 * it. Missing/checking packages fail explicitly without a model fallback. */
int ascolto_local_stt_begin_id(ascolto_local_models_t *, ascolto_local_stt_t *, const char *id);
/* Opens a session beside any normal one, without touching the snapshot: used
 * by live refinement so the post-call queue is not blocked. The model stays
 * non-removable until close_private. Failures are written only to error. */
int ascolto_local_stt_open_private(ascolto_local_models_t *, ascolto_local_stt_t *, const char *id,
    char *error, size_t error_cap);
void ascolto_local_stt_close_private(ascolto_local_models_t *, ascolto_local_stt_t *);
#ifdef ASCOLTO_LOCAL_STT_TEST_MANIFEST
uint64_t ascolto_local_models_test_hash_count(ascolto_local_models_t *, const char *id);
int ascolto_local_models_test_first_hash(ascolto_local_models_t *);
#endif
void ascolto_local_stt_end(ascolto_local_models_t *, ascolto_local_stt_t *);
int ascolto_local_stt_transcribe(ascolto_local_models_t *, ascolto_local_stt_t *, const float *, int,
    const char *language, const char *keywords, ascolto_stt_text_t *);
/* False when the loaded adapter has no words API; transcribe_words then fails. */
bool ascolto_local_stt_has_words(const ascolto_local_stt_t *);
int ascolto_local_stt_transcribe_words(ascolto_local_models_t *, ascolto_local_stt_t *, const float *, int,
    const char *language, const char *keywords, ascolto_stt_text_t *,
    ascolto_stt_word_t *words, int words_cap, int *word_count);
#ifdef __cplusplus
}
#endif
#endif
