#ifndef ASCOLTO_LIVE_ARCHIVE_H
#define ASCOLTO_LIVE_ARCHIVE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int64_t segment;
    uint32_t ordinal;
    bool mic, refined;
    double start_s, end_s;
    const char *text, *language, *translation, *status;
} ascolto_live_archive_row_t;

/* Folds caption, correction and translation events, then visits the final
   rows in recording order. Missing timestamps in legacy rows are -1. */
typedef bool (*ascolto_live_archive_visit_t)(void *, const ascolto_live_archive_row_t *);
int ascolto_live_archive_read(const char *path, ascolto_live_archive_visit_t visit, void *context);
int ascolto_live_archive_read_until(const char *path, ascolto_live_archive_visit_t visit, void *context,
                                    bool (*cancelled)(void *), void *cancel_context);
void ascolto_live_translation_summary(const char *path, int *ok, int *unavailable);

#ifdef __cplusplus
}
#endif
#endif
