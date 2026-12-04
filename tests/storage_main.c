#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE 700
#include "ascolto/storage.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
static int failed, checks;
#define CHECK(value)                                                           \
  do {                                                                         \
    checks++;                                                                  \
    if (!(value)) {                                                            \
      fprintf(stderr, "Storage check failed at line %d: %s\n", __LINE__,       \
              #value);                                                         \
      failed++;                                                                \
    }                                                                          \
  } while (0)
static int count(ascolto_db_t *db, const char *query) {
  sqlite3_stmt *s = NULL;
  int n = -1;
  if (!sqlite3_prepare_v2(ascolto_db_sqlite(db), query, -1, &s, NULL) &&
      sqlite3_step(s) == SQLITE_ROW)
    n = sqlite3_column_int(s, 0);
  sqlite3_finalize(s);
  return n;
}
static char *contents(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f)
    return NULL;
  fseek(f, 0, SEEK_END);
  long size = ftell(f);
  rewind(f);
  char *data = calloc(1, (size_t)size + 1);
  if (data)
    fread(data, 1, (size_t)size, f);
  fclose(f);
  return data;
}
/* Call images and manual corrections: copies beside the transcript,
 * Markdown placement, append-only history and its folder export. */
static void images_and_corrections(void) {
  char directory[] = "/tmp/ascolto-images-XXXXXX";
  if (!mkdtemp(directory))
    return;
  char config[1024], folder[1100], md[1200], jsonl[1200], original[1200],
      edits[1200];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  snprintf(folder, sizeof(folder), "%s/Call", directory);
  CHECK(!mkdir(folder, 0700));
  snprintf(md, sizeof(md), "%s/transcript.md", folder);
  snprintf(jsonl, sizeof(jsonl), "%s/transcript.jsonl", folder);
  snprintf(edits, sizeof(edits), "%s/transcript-edits.jsonl", folder);
  snprintf(original, sizeof(original), "%s/Screen shot 1.png", directory);
  FILE *file = fopen(original, "wb");
  CHECK(file != NULL);
  if (file) {
    fputs("PNGDATA", file);
    fclose(file);
  }
  ascolto_db_session_t values = {.started_at_ms = ascolto_db_now_ms(),
                                 .capture_backend = "coreaudio",
                                 .call_title = "Images"};
  int64_t session = 0;
  CHECK(!ascolto_storage_session(config, &values, md, jsonl, &session));
  ascolto_storage_writer_t writer = {.session = session};
  ascolto_db_utterance_t turn = {.session_id = session, .start_ms = 1000,
                                 .end_ms = 2000, .channel = "SYS",
                                 .speaker_label = "SPEAKER_1",
                                 .text = "First turn"};
  CHECK(!ascolto_storage_write(config, &writer, &turn));
  turn.start_ms = 5000;
  turn.end_ms = 6000;
  turn.text = "Second turn";
  CHECK(!ascolto_storage_write(config, &writer, &turn));

  int64_t first = 0, second = 0;
  char copy[1300], copy2[1300];
  snprintf(copy, sizeof(copy), "%s/Screenshots/Screen shot 1.png", folder);
  snprintf(copy2, sizeof(copy2), "%s/Screenshots/Screen shot 1 2.png", folder);
  ascolto_db_t *db = NULL;
  CHECK(!ascolto_storage_open(config, &db));
  CHECK(!sqlite3_exec(ascolto_db_sqlite(db), "CREATE TRIGGER fail_queue BEFORE INSERT "
      "ON export_outbox BEGIN SELECT RAISE(ABORT,'fixture queue failure'); END", NULL, NULL, NULL));
  CHECK(ascolto_storage_image_add(config, session, original, 3456, "screenshot", 1234, &first));
  CHECK(first == 0 && access(copy, F_OK) != 0 && count(db, "SELECT count(*) FROM call_images") == 0);
  CHECK(!sqlite3_exec(ascolto_db_sqlite(db), "DROP TRIGGER fail_queue", NULL, NULL, NULL));
  CHECK(!ascolto_storage_image_add(config, session, original, 3456, "screenshot", 1234, &first));
  CHECK(first > 0 && !access(copy, R_OK) && count(db, "SELECT count(*) FROM call_images") == 1);
  CHECK(!ascolto_storage_image_add(config, session, original, 9000, "dropped", 0, &second));
  CHECK(second > first);
  char *text = contents(copy);
  CHECK(text && !strcmp(text, "PNGDATA"));
  free(text);
  CHECK(access(copy2, R_OK) == 0);
  text = contents(md);
  /* The first image sits between the turns, the second after the last. */
  char *one = text ? strstr(text, "First turn") : NULL;
  char *image = text ? strstr(text, "![00:00:03.456](<Screenshots/Screen shot 1.png>)") : NULL;
  char *two = text ? strstr(text, "Second turn") : NULL;
  char *last = text ? strstr(text, "![00:00:09](<Screenshots/Screen shot 1 2.png>)") : NULL;
  CHECK(one && image && two && last && one < image && image < two && two < last);
  free(text);
  CHECK(!ascolto_storage_image_move(config, second, 0));
  text = contents(md);
  last = text ? strstr(text, "Screen shot 1 2.png") : NULL;
  one = text ? strstr(text, "First turn") : NULL;
  CHECK(last && one && last < one);
  free(text);
  CHECK(!ascolto_storage_image_remove(config, second));
  CHECK(access(copy2, F_OK) != 0 && access(original, R_OK) == 0);
  text = contents(md);
  CHECK(text && !strstr(text, "Screen shot 1 2.png"));
  free(text);
  CHECK(ascolto_storage_image_remove(config, second) == SQLITE_NOTFOUND);

  int64_t utterance = 0;
  sqlite3_stmt *query = NULL;
  if (!sqlite3_prepare_v2(ascolto_db_sqlite(db),
                          "SELECT id FROM utterances WHERE text='First turn'",
                          -1, &query, NULL) &&
      sqlite3_step(query) == SQLITE_ROW)
    utterance = sqlite3_column_int64(query, 0);
  sqlite3_finalize(query);
  CHECK(utterance > 0);
  CHECK(access(edits, F_OK) != 0);
  CHECK(ascolto_storage_utterance_text(config, utterance, "  \n", "user") ==
        SQLITE_MISUSE);
  CHECK(!ascolto_storage_utterance_text(config, utterance, "First turn",
                                        "user"));
  CHECK(count(db, "SELECT count(*) FROM utterance_edits") == 0);
  CHECK(!sqlite3_exec(ascolto_db_sqlite(db), "CREATE TRIGGER reject_history BEFORE INSERT ON "
      "call_aux_files BEGIN SELECT RAISE(ABORT,'history registration failure'); END", NULL, NULL, NULL));
  CHECK(!ascolto_storage_utterance_text(config, utterance, "Fixed turn", "user"));
  CHECK(ascolto_storage_publish(db, session) != SQLITE_OK);
  CHECK(access(edits, F_OK) != 0 && count(db, "SELECT count(*) FROM export_outbox") == 1);
  CHECK(!sqlite3_exec(ascolto_db_sqlite(db), "DROP TRIGGER reject_history", NULL, NULL, NULL));
  CHECK(!ascolto_storage_publish(db, session));
  CHECK(access(edits, R_OK) == 0 && count(db, "SELECT count(*) FROM export_outbox") == 0);
  CHECK(!ascolto_storage_utterance_text(config, utterance, "First turn",
                                        "user"));
  CHECK(count(db, "SELECT count(*) FROM utterance_edits WHERE field='text'") ==
        2);
  CHECK(count(db, "SELECT count(*) FROM utterances WHERE text='First turn'") ==
        1);
  char created[64];
  CHECK(!ascolto_storage_utterance_speaker(config, utterance, NULL, "user",
                                           created, sizeof(created)));
  CHECK(!strcmp(created, "SPEAKER_2"));
  CHECK(count(db, "SELECT count(*) FROM speakers WHERE channel='SYS'") == 2);
  CHECK(!ascolto_storage_utterance_speaker(config, utterance, "SPEAKER_1",
                                           "user", created, sizeof(created)));
  CHECK(!*created);
  CHECK(count(db, "SELECT count(*) FROM utterance_edits WHERE "
                  "field='speaker'") == 2);
  text = contents(edits);
  CHECK(text && strstr(text, "\"before\":\"First turn\"") &&
        strstr(text, "\"after\":\"Fixed turn\"") &&
        strstr(text, "\"start_ms\":1000") &&
        strstr(text, "\"after\":\"SPEAKER_2\"") &&
        strstr(text, "\"author\":\"user\""));
  free(text);
  text = contents(md);
  CHECK(text && strstr(text, "First turn"));
  free(text);
  /* Deleting the call removes its images and history with it. */
  CHECK(!ascolto_storage_session_delete(config, session));
  CHECK(count(db, "SELECT count(*) FROM call_images") == 0);
  CHECK(count(db, "SELECT count(*) FROM utterance_edits") == 0);
  ascolto_db_close(db);
}
/* Both imports point to the same external file. The first new attachment
 * reserves a private copy before writing even when there are no text edits. */
static void imported_images(void) {
  char directory[] = "/tmp/ascolto-import-images-XXXXXX";
  CHECK(mkdtemp(directory) != NULL);
  char config[256], image[256], md[256], jsonl[256], screenshots[256];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  snprintf(image, sizeof(image), "%s/Original.png", directory);
  snprintf(screenshots, sizeof(screenshots), "%s/Screenshots", directory);
  FILE *file = fopen(image, "w");
  CHECK(file != NULL);
  if (!file) return;
  fputs("original", file);
  fclose(file);
  for (int hour = 10; hour <= 11; hour++) {
    snprintf(md, sizeof(md), "%s/2026-10-15_%d-00-00_call.md", directory, hour);
    snprintf(jsonl, sizeof(jsonl), "%s/2026-10-15_%d-00-00_call.jsonl", directory, hour);
    file = fopen(md, "w");
    CHECK(file != NULL);
    if (!file) return;
    fputs("- ![00:00:00.123](<Original.png>)\n", file);
    fclose(file);
    file = fopen(jsonl, "w");
    CHECK(file != NULL);
    if (!file) return;
    fputs("{\"event\":\"session_end\",\"duration_s\":1}\n", file);
    fclose(file);
  }
  ascolto_db_t *db = NULL;
  CHECK(!ascolto_storage_open(config, &db));
  CHECK(!ascolto_db_setting_set(db, "output_dir", directory));
  CHECK(!ascolto_storage_bootstrap(config, "macos"));
  CHECK(count(db, "SELECT count(*) FROM call_images WHERE external_source=1 AND offset_ms=123") == 2);
  int64_t session = count(db, "SELECT min(session_id) FROM call_images");
  int64_t borrowed = count(db, "SELECT min(id) FROM call_images");
  int64_t added = 0;
  CHECK(!ascolto_storage_image_add(config, session, image, 125, "dropped", 0, &added));
  CHECK(added > borrowed && count(db, "SELECT count(*) FROM call_images WHERE external_source=0 "
                                     "AND path LIKE '%/Edited transcripts/call-%/Screenshots/Original.png'") == 1);
  CHECK(access(screenshots, F_OK) != 0);
  CHECK(!ascolto_storage_image_remove(config, borrowed));
  CHECK(!ascolto_storage_image_remove(config, added));
  char *data = contents(image);
  CHECK(data && !strcmp(data, "original"));
  free(data);
  CHECK(count(db, "SELECT count(*) FROM call_images WHERE external_source=1") == 1);
  ascolto_db_close(db);
}

int main(void) {
  images_and_corrections();
  imported_images();
  char *vocabulary =
      ascolto_storage_vocabulary(" Alpha, Beta\nName with spaces ");
  CHECK(vocabulary &&
        !strcmp(vocabulary, "[\"Alpha\",\"Beta\",\"Name with spaces\"]"));
  free(vocabulary);
  char directory[] = "/tmp/ascolto-storage-XXXXXX";
  if (!mkdtemp(directory))
    return 1;
  char call[1024], child[1100];
  CHECK(!ascolto_storage_call_directory(directory, "../Team / Sync!", call, sizeof(call)));
  CHECK(strstr(call, "_team-sync") != NULL);
  snprintf(child,sizeof(child),"%s/Data",call);
  struct stat folder_mode;
  CHECK(!stat(child,&folder_mode) && S_ISDIR(folder_mode.st_mode) && (folder_mode.st_mode&0777)==0700);
  char short_path[4];
  CHECK(ascolto_storage_call_directory(directory,"Call",short_path,sizeof(short_path)) != 0);
  char config[1024], md[1024], jsonl[1024], audio[1024];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  snprintf(md, sizeof(md), "%s/Ω's call.md", directory);
  snprintf(jsonl, sizeof(jsonl), "%s/Ω's call.jsonl", directory);
  snprintf(audio, sizeof(audio), "%s/Ω's call.m4a", directory);
  ascolto_db_session_t values = {.started_at_ms = ascolto_db_now_ms(),
                                 .capture_backend = "coreaudio",
                                 .call_title = "Client's Ω",
                                 .source_app = "Fixture",
                                 .vocabulary_snapshot_json = "[\"Whistle\"]"};
  int64_t session = 0;
  CHECK(!ascolto_storage_session(config, &values, md, jsonl, &session));
  CHECK(session > 0);
  ascolto_db_t *db = NULL;
  CHECK(!ascolto_storage_open(config, &db));
  CHECK(count(db, "SELECT count(*) FROM export_outbox") == 0);
  ascolto_storage_writer_t writer = {0};
  ascolto_db_utterance_t turn = {.session_id = session,
                                 .start_ms = 100,
                                 .end_ms = 900,
                                 .channel = "MIC",
                                 .speaker_label = "ME",
                                 .text = "Unicode Ω and apostrophe's text",
                                 .language = "en",
                                 .source_app = "App's name"};
  turn.metadata_json = "{\"ttft_ms\":123,\"rms_db\":-27}";
  CHECK(!ascolto_storage_write(config, &writer, &turn));
  char *text = contents(jsonl);
  CHECK(text && strstr(text, "Unicode Ω") && strstr(text, "\"ttft_ms\":123"));
  free(text);
  CHECK(!sqlite3_exec(
      ascolto_db_sqlite(db),
      "CREATE TRIGGER fail_transcript BEFORE INSERT ON utterances BEGIN SELECT "
      "RAISE(ABORT,'fixture_failure'); END",
      NULL, NULL, NULL));
  char queued_text[] = "Retained queued phrase";
  char queued_metadata[] = "{\"ttft_ms\":456}";
  turn.text = queued_text;
  turn.metadata_json = queued_metadata;
  turn.start_ms = 1000;
  turn.end_ms = 1800;
  CHECK(ascolto_storage_write(config, &writer, &turn) < 0);
  CHECK(writer.head != NULL);
  memset(queued_text, 'x', strlen(queued_text));
  memset(queued_metadata, 'x', strlen(queued_metadata));
  CHECK(count(db, "SELECT count(*) FROM utterances") == 1);
  text = contents(jsonl);
  CHECK(text && !strstr(text, "Retained queued phrase"));
  free(text);
  CHECK(!sqlite3_exec(ascolto_db_sqlite(db), "DROP TRIGGER fail_transcript",
                      NULL, NULL, NULL));
  CHECK(!ascolto_storage_flush(config, &writer));
  CHECK(writer.head == NULL);
  CHECK(count(db, "SELECT count(*) FROM utterances") == 2);
  text = contents(jsonl);
  CHECK(text && strstr(text, "Retained queued phrase") &&
        strstr(text, "\"ttft_ms\":456"));
  free(text);
  /* Fail the second atomic publication after the first path was replaced. */
  CHECK(!unlink(jsonl));
  CHECK(!mkdir(jsonl, 0700));
  turn.text = "Durable outbox phrase";
  turn.metadata_json = NULL;
  turn.start_ms = 2000;
  turn.end_ms = 2800;
  CHECK(ascolto_storage_write(config, &writer, &turn) > 0);
  CHECK(writer.head == NULL);
  CHECK(count(db, "SELECT count(*) FROM utterances") == 3);
  CHECK(count(db, "SELECT count(*) FROM export_outbox") == 1);
  CHECK(!rmdir(jsonl));
  CHECK(!ascolto_storage_flush(config, &writer));
  CHECK(count(db, "SELECT count(*) FROM export_outbox") == 0);
  CHECK(
      !ascolto_storage_state(config, session, "completed",
                             "{\"duration_s\":3.8,\"calendar_notes\":\"Agenda "
                             "Ω\",\"capture_dropped_samples\":60800}"));
  text = contents(jsonl);
  CHECK(text && strstr(text, "\"duration_s\":3.8") &&
        strstr(text, "Agenda Ω") && strstr(text, "Durable outbox phrase"));
  free(text);
  CHECK(!ascolto_storage_archive(config, md, audio, "ready"));
  CHECK(count(db, "SELECT count(*) FROM artifacts WHERE kind='audio_m4a' AND "
                  "state='ready'") == 1);
  char restored_md[1024], restored_jsonl[1024];
  CHECK(!ascolto_storage_latest_transcript(config, restored_md,
                                           sizeof(restored_md), restored_jsonl,
                                           sizeof(restored_jsonl)));
  char canonical_md[4096], canonical_jsonl[4096];
  CHECK(realpath(md, canonical_md) && realpath(jsonl, canonical_jsonl));
  CHECK(!strcmp(restored_md, canonical_md) &&
        !strcmp(restored_jsonl, canonical_jsonl));
  CHECK(count(db, "SELECT count(*) FROM sessions") == 1);
  CHECK(!sqlite3_exec(
      ascolto_db_sqlite(db),
      "UPDATE artifacts SET state='pending' WHERE kind='transcript_md'", NULL,
      NULL, NULL));
  CHECK(!ascolto_storage_latest_transcript(config, restored_md,
                                           sizeof(restored_md), restored_jsonl,
                                           sizeof(restored_jsonl)));
  CHECK(!restored_md[0] && !restored_jsonl[0]);
  CHECK(!sqlite3_exec(
      ascolto_db_sqlite(db),
      "UPDATE artifacts SET state='ready' WHERE kind='transcript_md'", NULL,
      NULL, NULL));
  /* A newer transcription version belongs to its original call and must not
   * replace the latest-call shortcuts after restart. */
  char version_md[1024], version_jsonl[1024], version_metadata[128];
  snprintf(version_md, sizeof(version_md), "%s/version.md", directory);
  snprintf(version_jsonl, sizeof(version_jsonl), "%s/version.jsonl", directory);
  snprintf(version_metadata, sizeof(version_metadata), "{\"native_transcription_source_session\":%lld}", (long long)session);
  values.metadata_json = version_metadata;
  int64_t version_session = 0;
  CHECK(!ascolto_storage_session(config, &values, version_md, version_jsonl, &version_session));
  CHECK(version_session > session);
  CHECK(!ascolto_storage_latest_transcript(config, restored_md, sizeof(restored_md), restored_jsonl, sizeof(restored_jsonl)));
  CHECK(!strcmp(restored_md, canonical_md) && !strcmp(restored_jsonl, canonical_jsonl));
  ascolto_db_close(db);
  char cwd[4096];
  CHECK(getcwd(cwd, sizeof(cwd)) != NULL);
  CHECK(!chdir(directory));
  CHECK(!ascolto_storage_open("local.json", &db));
  ascolto_db_close(db);
  CHECK(!chdir(cwd));
  printf("Native storage lifecycle/commit queue/export recovery: %d checks, %d "
         "failures\n",
         checks, failed);
  return failed ? 1 : 0;
}
