#ifndef ASCOLTO_STORAGE_H
#define ASCOLTO_STORAGE_H
#include "ascolto/database.h"
#include <stdbool.h>
typedef struct ascolto_pending_turn ascolto_pending_turn_t;
typedef struct {
  ascolto_pending_turn_t *head, *tail;
  int64_t session;
} ascolto_storage_writer_t;
/* Failed DB commits stay in this in-memory queue; publication failures use the
 * durable outbox. */
int ascolto_storage_write(const char *config, ascolto_storage_writer_t *writer,
                          const ascolto_db_utterance_t *turn);
int ascolto_storage_flush(const char *config, ascolto_storage_writer_t *writer);
/* All functions run before UI startup or on existing background action/consumer
 * workers. */
int ascolto_storage_open(const char *config, ascolto_db_t **out);
/* Rename a call: the archive title is what the list shows, while artifact file
 * names never change. An empty title is refused. */
int ascolto_storage_session_title(const char *config, int64_t session,
                                  const char *title);
/* Remove a call and its local retranscription versions from the archive. Their
 * folders belong to the caller, which moves them to the Trash first. */
int ascolto_storage_session_delete(const char *config, int64_t session);
/* Rename one speaker, or merge it into another on the same channel: the caller
 * names the kept speaker in merge_into, every utterance moves there before the
 * renamed row is removed, and a plain rename passes NULL for merge_into. Labels
 * stay unique per session and channel, so a duplicate rename fails instead of
 * leaving the call half-changed. */
int ascolto_storage_speaker_rename(const char *config, int64_t session,
                                    const char *channel, const char *label,
                                    const char *new_label,
                                    const char *merge_into);
/* Create one private call folder with Data/ and Audio/ subdirectories. */
int ascolto_storage_call_directory(const char *root, const char *title,
                                    char *out, size_t capacity);
/* Restore archive shortcuts without creating a live session or changing
 * counters. */
int ascolto_storage_latest_transcript(const char *config, char *markdown,
                                      size_t markdown_cap, char *jsonl,
                                      size_t jsonl_cap);
int ascolto_storage_bootstrap(const char *config, const char *platform);
int ascolto_storage_get(ascolto_db_t *db, const char *key, char *out,
                        size_t cap);
int ascolto_storage_set(ascolto_db_t *db, const char *key, const char *value);
/* Empty or missing text keeps the caller's native default. */
void ascolto_storage_read_text(ascolto_db_t *db, const char *key, char *out,
                               size_t cap);
typedef struct { const char *key, *value; } ascolto_storage_setting_t;
/* The caller owns the transaction, including any keyword update. */
int ascolto_storage_set_many(ascolto_db_t *db,
                             const ascolto_storage_setting_t *settings,
                             size_t count);
char *ascolto_storage_vocabulary(const char *keywords);
int ascolto_storage_keywords(ascolto_db_t *db, char *out, size_t cap);
int ascolto_storage_set_keywords(ascolto_db_t *db, const char *text);
int ascolto_storage_session(const char *config,
                            const ascolto_db_session_t *values, const char *md,
                            const char *jsonl, int64_t *session);
int ascolto_storage_state(const char *config, int64_t session,
                          const char *state, const char *metadata_json);
int ascolto_storage_artifact(const char *config, int64_t session,
                             const char *kind, const char *path,
                             const char *state);
int ascolto_storage_archive(const char *config, const char *transcript,
                            const char *archive, const char *state);
/* The call's two mono channel recordings, under the per-channel artifact kinds
 * (audio_mic_flac and audio_sys_flac hold a channel's recording whatever its
 * codec: macOS writes AAC M4A, Linux FLAC). Both rows change together. */
int ascolto_storage_archive_channels(const char *config, const char *transcript,
                                     const char *mic, const char *sys,
                                     const char *state);
/* Call images (screenshots, clipboard and dropped images). The source file is
 * copied unchanged into the call's Screenshots/ folder beside its transcript,
 * under a unique name, and is never modified; the row belongs to the call
 * session. offset_ms is call-relative; captured_at_ms is 0 when unknown.
 * Every change republishes transcript.md, where images sit between turns. */
int ascolto_storage_image_add(const char *config, int64_t session,
                              const char *source_path, int64_t offset_ms,
                              const char *source, int64_t captured_at_ms,
                              int64_t *image);
int ascolto_storage_image_move(const char *config, int64_t image,
                               int64_t offset_ms);
/* Removes the row and the call's copy; the user's original is untouched. */
int ascolto_storage_image_remove(const char *config, int64_t image);
/* Manual corrections of one turn, recorded in its history with the author
 * ("user" or a model id). The text must not be empty. A speaker change stays
 * inside the turn's channel; a NULL or empty label creates the next
 * SPEAKER_n there, whose label is copied to created_label. Restoring an
 * earlier value is the same call with that value: history is append-only. */
int ascolto_storage_utterance_text(const char *config, int64_t utterance,
                                   const char *text, const char *author);
int ascolto_storage_utterance_speaker(const char *config, int64_t utterance,
                                      const char *label, const char *author,
                                      char *created_label, size_t capacity);
int ascolto_storage_publish(ascolto_db_t *db, int64_t session);
#endif
