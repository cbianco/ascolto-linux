#include "transcript.h"
#include "ascolto/ai_settings.h"
#include "ascolto/filesystem.h"
#include "ascolto/json.h"
#include "ascolto/storage.h"
#include "ascolto/deferred_store.h"
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static char *session_metadata(ascolto_live_app_t *app, bool manual,
                              double duration) {
  char *buffer = NULL;
  size_t size = 0;
  FILE *out = open_memstream(&buffer, &size);
  if (!out)
    return NULL;
  if (duration < 0)
    fprintf(out, "{\"manual\":%s", manual ? "true" : "false");
  else
    fprintf(
        out,
        "{\"manual\":%s,\"duration_s\":%.3f,\"utterances\":%d,\"remote_"
        "speakers\":%d,\"capture_dropped_"
        "samples\":%lld,\"padded_mic_samples\":%lld,\"padded_sys_samples\":%"
        "lld",
        manual ? "true" : "false", duration, app->session_utterance_count,
        app->diarizer.num_speakers, (long long)app->capture_dropped_samples,
        (long long)app->capture_padded_samples[0],
        (long long)app->capture_padded_samples[1]);
  fprintf(out, ",\"transcription_pipeline\":\"model-audio-chunks-v2\"");
  fprintf(out, ",\"local_model\":\"%s\",\"transcription_failed\":%s", app->local_stt.id, app->transcription_error ? "true" : "false");
  fprintf(out, ",\"post_call\":%s,\"retain_audio\":%s,\"cloud_recap\":%s,\"recap_tts\":%s",
          app->deferred_worker ? "true" : "false", app->files.retain_audio ? "true" : "false",
          app->config.cloud_recap ? "true" : "false", app->config.recap_tts ? "true" : "false");
  fprintf(out, ",\"audio_write_failed\":%s", app->files.storage_error ? "true" : "false");
  const char *keys[] = {"mic",          "in_app",         "out_app",
                        "window_title", "calendar_title", "calendar_organizer",
                        "attendees",    "calendar_notes", "audio_m4a", "transcript_md", "recap_python"};
  const char *values[] = {app->active_mic_name,
                          app->active_in_apps,
                          app->active_out_apps,
                          app->call_meta.window_title,
                          app->call_meta.calendar_title,
                          app->call_meta.calendar_organizer,
                          app->call_meta.calendar_attendees,
                          app->call_meta.calendar_notes,
                          app->files.save_audio ? app->files.m4a_path : "", app->files.md_path, app->config.recap_python};
  for (unsigned i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
    fprintf(out, ",\"%s\":", keys[i]);
    ascolto_write_json_string(out, values[i]);
  }
  fprintf(out, "}");
  fclose(out);
  return buffer;
}

void ascolto_archive_channel_paths(const char *audio_folder, char *mic, char *sys, size_t size) {
  snprintf(mic, size, "%s/microphone.m4a", audio_folder);
  snprintf(sys, size, "%s/call.m4a", audio_folder);
}

int ascolto_transcript_open(ascolto_live_app_t *app, bool manual) {
  if (app->files.storage_writer.head &&
      ascolto_storage_flush(app->config.config_path,
                            &app->files.storage_writer))
    return -1;
  memset(&app->files, 0, sizeof(app->files));
  char directory[900];
  const char *title = app->call_meta.calendar_title[0] ? app->call_meta.calendar_title : app->call_meta.window_title;
  if (ascolto_storage_call_directory(app->config.output_dir, title, directory, sizeof(directory))) return -1;
  snprintf(app->files.md_path, sizeof(app->files.md_path), "%s/transcript.md", directory);
  snprintf(app->files.jsonl_path, sizeof(app->files.jsonl_path), "%s/Data/transcript.jsonl", directory);
  snprintf(app->files.mic_raw_path, sizeof(app->files.mic_raw_path), "%s/Audio/.mic.f32", directory);
  snprintf(app->files.sys_raw_path, sizeof(app->files.sys_raw_path), "%s/Audio/.sys.f32", directory);
  /* The call's audio is its two channel files; m4a_path names the microphone
     one, and the call side sits beside it (ascolto_archive_channel_paths). */
  snprintf(app->files.m4a_path, sizeof(app->files.m4a_path), "%s/Audio/microphone.m4a", directory);

  app->files.retain_audio = app->config.save_audio || app->config.cloud_recap;
  app->files.save_audio = app->files.retain_audio || app->deferred_worker;
  char keywords[4096];
  ascolto_config_load_keywords(&app->config, keywords, sizeof(keywords));
  char *vocabulary = ascolto_storage_vocabulary(keywords);
  if (!vocabulary)
    return -1;
  char *metadata = session_metadata(app, manual, -1);
  if (!metadata) {
    free(vocabulary);
    return -1;
  }
  ascolto_db_session_t values = {.started_at_ms = ascolto_db_now_ms(),
                                 .capture_backend = "coreaudio",
                                 .call_title = app->call_meta.window_title,
                                 .meeting_title = app->call_meta.calendar_title,
                                 .source_app = app->active_in_apps,
                                 .vocabulary_snapshot_json = vocabulary,
                                 .metadata_json = metadata};
  int rc = ascolto_storage_session(app->config.config_path, &values,
                                   app->files.md_path, app->files.jsonl_path,
                                   &app->files.database_session);
  free(vocabulary);
  free(metadata);
  if (rc) {
    app->files.storage_error = rc;
    return -1;
  }
  if (app->files.save_audio) {
    int mic_fd = open(app->files.mic_raw_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    int sys_fd = open(app->files.sys_raw_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    app->files.mic_raw = mic_fd >= 0 ? fdopen(mic_fd, "wb") : NULL;
    app->files.sys_raw = sys_fd >= 0 ? fdopen(sys_fd, "wb") : NULL;
    if (mic_fd >= 0 && !app->files.mic_raw) close(mic_fd);
    if (sys_fd >= 0 && !app->files.sys_raw) close(sys_fd);
    if (!app->files.mic_raw || !app->files.sys_raw) {
      if (app->files.mic_raw) fclose(app->files.mic_raw);
      if (app->files.sys_raw) fclose(app->files.sys_raw);
      app->files.mic_raw = app->files.sys_raw = NULL;
      app->files.storage_error = SQLITE_IOERR;
      ascolto_storage_state(app->config.config_path, app->files.database_session, "failed", NULL);
      return -1;
    }
    if (app->files.mic_raw)
      chmod(app->files.mic_raw_path, 0600);
    if (app->files.sys_raw)
      chmod(app->files.sys_raw_path, 0600);
    if (app->files.retain_audio) {
      char audio[1024], mic[1100], sys[1100];
      snprintf(audio, sizeof(audio), "%s/Audio", directory);
      ascolto_archive_channel_paths(audio, mic, sys, sizeof(mic));
      ascolto_storage_artifact(app->config.config_path, app->files.database_session,
                               "audio_mic_flac", mic, "pending");
      ascolto_storage_artifact(app->config.config_path, app->files.database_session,
                               "audio_sys_flac", sys, "pending");
    }
  }
  if (app->deferred_worker) {
    /* Freeze interpretation and output preferences before the first captured frame. */
    ascolto_keywords_append_attendees(keywords, sizeof(keywords),
                                      app->call_meta.calendar_attendees);
    metadata = session_metadata(app, manual, -1);
    ascolto_deferred_store_t *store = NULL;
    rc = metadata ? ascolto_deferred_store_open(app->config.config_path, &store) : SQLITE_NOMEM;
    ascolto_deferred_enqueue_t job = {.session_id = app->files.database_session,
      .model_id = app->local_stt.id, .language = app->config.language, .keywords = keywords,
      .mic_path = app->files.mic_raw_path, .sys_path = app->files.sys_raw_path,
      .diarizer_threshold = app->config.diarizer_threshold, .metadata_json = metadata};
    if (!rc) rc = ascolto_deferred_record(store, &job, &app->files.deferred_job);
    ascolto_deferred_store_close(store);
    free(metadata);
    if (rc) {
      fclose(app->files.mic_raw); fclose(app->files.sys_raw);
      app->files.mic_raw = app->files.sys_raw = NULL;
      app->files.storage_error = rc;
      ascolto_storage_state(app->config.config_path, app->files.database_session, "failed", NULL);
      return -1;
    }
  }
  return 0;
}

void ascolto_transcript_write_turn(ascolto_live_app_t *app,
                                   ascolto_channel_t channel, double start_s,
                                   double end_s, float rms_db,
                                   const ascolto_voiceprint_t *vp,
                                   const ascolto_transcript_result_t *tr,
                                   const char *speaker, float sim,
                                   bool is_new) {
  const char *source = channel == ASCOLTO_CHANNEL_MIC
                           ? (app->active_in_apps[0] ? app->active_in_apps
                                                     : app->active_mic_name)
                           : app->active_out_apps;
  ascolto_db_utterance_t turn = {.session_id = app->files.database_session,
                                 .start_ms = (int64_t)(start_s * 1000 + 0.5),
                                 .end_ms = (int64_t)(end_s * 1000 + 0.5),
                                 .channel = ascolto_channel_name(channel),
                                 .speaker_label = speaker,
                                 .text = tr->text,
                                 .language = tr->language,
                                 .source_app = source};
  char timing[32];
  if (app->local_stt.context) snprintf(timing, sizeof(timing), "null");
  else snprintf(timing, sizeof(timing), "%.1f", tr->ttft_ms);
  char metadata[512];
  snprintf(metadata, sizeof(metadata),
           "{\"is_new_speaker\":%s,\"similarity\":%.3f,\"f0_hz\":%.1f,\"rms_"
           "db\":%.1f,\"ttft_ms\":%s,\"local_model\":\"%s\"}",
           is_new ? "true" : "false", sim, vp->f0_mean_hz, rms_db, timing, app->local_stt.id);
  turn.metadata_json = metadata;
  int rc = ascolto_storage_write(app->config.config_path,
                                 &app->files.storage_writer, &turn);
  app->files.storage_error = rc;
  if (rc) {
    ascolto_diagnostic("Transcript storage failed code=%d", rc);
  }
}

void ascolto_transcript_close(ascolto_live_app_t *app, double elapsed) {
  if (app->files.mic_raw) {
    if (fflush(app->files.mic_raw) || fsync(fileno(app->files.mic_raw))) app->files.storage_error = SQLITE_IOERR;
    if (fclose(app->files.mic_raw)) app->files.storage_error = SQLITE_IOERR;
    app->files.mic_raw = NULL;
  }
  if (app->files.sys_raw) {
    if (fflush(app->files.sys_raw) || fsync(fileno(app->files.sys_raw))) app->files.storage_error = SQLITE_IOERR;
    if (fclose(app->files.sys_raw)) app->files.storage_error = SQLITE_IOERR;
    app->files.sys_raw = NULL;
  }
  int flush_rc = ascolto_storage_flush(app->config.config_path, &app->files.storage_writer);
  if (flush_rc) app->files.storage_error = flush_rc;
  char *metadata = session_metadata(app, app->manual_override_active, elapsed);
  int rc = ascolto_storage_state(
      app->config.config_path, app->files.database_session,
      app->files.storage_error || app->transcription_error ? "failed" : "completed", metadata);
  free(metadata);
  if (rc)
    app->files.storage_error = rc;
  if (app->deferred_worker && app->files.deferred_job) {
    ascolto_deferred_store_t *store = NULL;
    rc = ascolto_deferred_store_open(app->config.config_path, &store);
    if (!rc && !app->files.storage_error)
      rc = ascolto_deferred_seal(store, app->files.deferred_job, (int64_t)(elapsed * ASCOLTO_SAMPLE_RATE + 0.5));
    else if (!rc)
      rc = ascolto_deferred_finish(store, app->files.deferred_job, "failed", "audio_write_failed");
    ascolto_deferred_store_close(store);
    if (rc) app->files.storage_error = rc;
    ascolto_deferred_wake(app->deferred_worker);
    return;
  }
  bool use_ai = ascolto_ai_automatic_enabled(app->config.config_path);
  if (!app->files.storage_error && !app->transcription_error && app->session_utterance_count > 0)
    ascolto_ai_recap_start(app->config.config_path, app->files.md_path, true);
  if (app->files.save_audio && app->files.mic_raw_path[0] &&
      app->files.sys_raw_path[0]) {
    ascolto_config_t config = app->config;
    if (use_ai || app->files.storage_error || app->transcription_error)
      config.cloud_recap = false;
    ascolto_archive_finalize(&config, app->files.mic_raw_path,
                             app->files.sys_raw_path, app->files.m4a_path,
                             app->files.md_path);
  }
}
