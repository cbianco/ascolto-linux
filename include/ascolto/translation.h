#ifndef ASCOLTO_TRANSLATION_H
#define ASCOLTO_TRANSLATION_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Text-only translation helper transport. The helper is a long-lived child
 * process speaking one JSON object per line over stdin/stdout. */
typedef struct ascolto_translation ascolto_translation_t;

enum {
    ASCOLTO_TRANSLATION_OK = 0,
    ASCOLTO_TRANSLATION_TRANSPORT = -1,
    ASCOLTO_TRANSLATION_NOT_INSTALLED = -2,
    ASCOLTO_TRANSLATION_TIMEOUT = -3,
    ASCOLTO_TRANSLATION_INVALID = -4,
    ASCOLTO_TRANSLATION_UNSUPPORTED = -5,
    ASCOLTO_TRANSLATION_FAILED = -6
};

ascolto_translation_t *ascolto_translation_create(const char *helper_path);
void ascolto_translation_destroy(ascolto_translation_t *translation);

/* Returns ASCOLTO_TRANSLATION_OK and writes the translation to out. */
int ascolto_translation_translate(ascolto_translation_t *translation,
                                  const char *text, const char *source,
                                  const char *target, char *out, size_t out_cap,
                                  char *error, size_t error_cap);

/* Returns installed/supported/unsupported in out. */
int ascolto_translation_status(ascolto_translation_t *translation,
                               const char *source, const char *target,
                               char *out, size_t out_cap);

/* Resolves the helper beside the current executable or in the app bundle. */
int ascolto_translation_default_helper(char *out, size_t out_cap);

#ifdef __cplusplus
}
#endif

#endif
