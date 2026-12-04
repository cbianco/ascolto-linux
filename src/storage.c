#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE 700
#include "ascolto/storage.h"
#include "ascolto/ai_settings.h"
#include "ascolto/filesystem.h"
#include "ascolto/json.h"
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;

int ascolto_storage_call_directory(const char *root, const char *title,
                                    char *out, size_t capacity) {
  char slug[49] = {0}, stamp[40], child[2300];
  size_t length = 0;
  for (const unsigned char *p = (const unsigned char *)(title ? title : "");
       *p && length < sizeof(slug) - 1; p++) {
    unsigned char c = *p;
    if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) slug[length++] = c;
    else if (length && slug[length - 1] != '-') slug[length++] = '-';
  }
  while (length && slug[length - 1] == '-') slug[--length] = 0;
  struct timeval now;
  gettimeofday(&now, NULL);
  struct tm local;
  localtime_r(&now.tv_sec, &local);
  strftime(stamp, sizeof(stamp), "%Y-%m-%d_%H-%M-%S", &local);
  int count = snprintf(out, capacity, "%s/%s-%06ld_%s", root, stamp,
                       (long)now.tv_usec, length ? slug : "call");
  if (count < 0 || (size_t)count >= capacity || ascolto_mkdir_p(root) || mkdir(out, 0700)) return -1;
  const char *children[] = {"Data", "Audio"};
  for (unsigned i = 0; i < 2; i++) {
    count = snprintf(child, sizeof(child), "%s/%s", out, children[i]);
    if (count < 0 || (size_t)count >= sizeof(child) || mkdir(child, 0700)) return -1;
  }
  return 0;
}

int ascolto_storage_open(const char *config, ascolto_db_t **out) {
  if (!config || !*config)
    return SQLITE_MISUSE;
  char path[2300], error[256];
  snprintf(path, sizeof(path), "%s%s", strchr(config, '/') ? "" : "./", config);
  snprintf(strrchr(path, '/') + 1,
           sizeof(path) - (size_t)(strrchr(path, '/') + 1 - path),
           "ascolto.sqlite3");
  ascolto_mkdir_parent(path);
  int result = ascolto_db_open(path, ASCOLTO_DATABASE_BUSY_TIMEOUT_MS, out,
                               error, sizeof(error));
  if (result)
    fprintf(stderr, "[storage] Cannot open authoritative database: %s\n",
            error);
  return result;
}
static int run_storage_worker(const char *config, const char *action,
                              const char *option, const char *value) {
  char script[2300], python[2300];
  if (ascolto_ai_worker_paths("ascolto_runtime.py", script, sizeof(script),
                              python, sizeof(python)))
    return -1;
  char *args[] = {python, "-B", script, "--config", (char *)config,
                  (char *)option, (char *)value, (char *)action, NULL};
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null",
                                   O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null",
                                   O_WRONLY, 0);
  pid_t pid;
  int result = posix_spawnp(&pid, python, &actions, NULL, args, environ);
  posix_spawn_file_actions_destroy(&actions);
  if (result)
    return -1;
  int status;
  while (waitpid(pid, &status, 0) < 0)
    if (errno != EINTR)
      return -1;
  if (!WIFEXITED(status) || WEXITSTATUS(status)) {
    fprintf(stderr, "[storage] Legacy adoption/export recovery failed; "
                    "existing files retained.\n");
    return -1;
  }
  return 0;
}
int ascolto_storage_bootstrap(const char *config, const char *platform) {
  return run_storage_worker(config, "bootstrap", "--platform", platform);
}

int ascolto_storage_get(ascolto_db_t *db, const char *key, char *out,
                        size_t cap) {
  int rc = ascolto_db_setting_get(db, key, out, cap);
  if (rc != SQLITE_MISUSE)
    return rc;
  sqlite3_stmt *s = NULL;
  rc = sqlite3_prepare_v2(ascolto_db_sqlite(db),
                          "SELECT value FROM native_settings WHERE key=?", -1,
                          &s, NULL);
  if (!rc) {
    sqlite3_bind_text(s, 1, key, -1, SQLITE_TRANSIENT);
    rc = sqlite3_step(s);
    if (rc == SQLITE_ROW) {
      snprintf(out, cap, "%s", sqlite3_column_text(s, 0));
      rc = SQLITE_OK;
    } else if (rc == SQLITE_DONE)
      rc = SQLITE_NOTFOUND;
  }
  sqlite3_finalize(s);
  return rc;
}
int ascolto_storage_set(ascolto_db_t *db, const char *key, const char *value) {
  int rc = ascolto_db_setting_set(db, key, value);
  if (rc != SQLITE_MISUSE)
    return rc;
  sqlite3_stmt *s = NULL;
  rc = sqlite3_prepare_v2(ascolto_db_sqlite(db),
                          "INSERT INTO native_settings VALUES(?,?) ON "
                          "CONFLICT(key) DO UPDATE SET value=excluded.value",
                          -1, &s, NULL);
  if (!rc) {
    sqlite3_bind_text(s, 1, key, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(s, 2, value, -1, SQLITE_TRANSIENT);
    rc = sqlite3_step(s) == SQLITE_DONE
             ? SQLITE_OK
             : sqlite3_errcode(ascolto_db_sqlite(db));
  }
  sqlite3_finalize(s);
  return rc;
}
void ascolto_storage_read_text(ascolto_db_t *db, const char *key, char *out,
                               size_t cap) {
  char value[2048];
  if (!ascolto_storage_get(db, key, value, sizeof(value)) && *value)
    snprintf(out, cap, "%s", value);
}
int ascolto_storage_set_many(ascolto_db_t *db,
                             const ascolto_storage_setting_t *settings,
                             size_t count) {
  for (size_t i = 0; i < count; i++) {
    int rc = ascolto_storage_set(db, settings[i].key, settings[i].value);
    if (rc)
      return rc;
  }
  return SQLITE_OK;
}
int ascolto_storage_keywords(ascolto_db_t *db, char *out, size_t cap) {
  sqlite3_stmt *s = NULL;
  out[0] = 0;
  int rc = sqlite3_prepare_v2(ascolto_db_sqlite(db),
                              "SELECT group_concat(text, ', ') FROM (SELECT "
                              "text FROM keywords WHERE enabled=1 ORDER BY id)",
                              -1, &s, NULL);
  if (!rc && sqlite3_step(s) == SQLITE_ROW) {
    const unsigned char *text = sqlite3_column_text(s, 0);
    snprintf(out, cap, "%s", text ? (const char *)text : "");
  }
  sqlite3_finalize(s);
  return rc;
}
int ascolto_storage_set_keywords(ascolto_db_t *db, const char *text) {
  int rc = sqlite3_exec(ascolto_db_sqlite(db), "DELETE FROM keywords", NULL,
                        NULL, NULL);
  if (rc)
    return rc;
  char *copy = strdup(text);
  if (!copy)
    return SQLITE_NOMEM;
  char *save = NULL;
  for (char *p = strtok_r(copy, ",\n\r", &save); p && !rc;
       p = strtok_r(NULL, ",\n\r", &save)) {
    while (*p == ' ' || *p == '\t')
      p++;
    size_t n = strlen(p);
    while (n && (p[n - 1] == ' ' || p[n - 1] == '\t'))
      p[--n] = 0;
    if (!n)
      continue;
    sqlite3_stmt *s = NULL;
    rc = sqlite3_prepare_v2(ascolto_db_sqlite(db),
                            "INSERT OR IGNORE INTO keywords(text) VALUES(?)",
                            -1, &s, NULL);
    if (!rc) {
      sqlite3_bind_text(s, 1, p, -1, SQLITE_TRANSIENT);
      rc = sqlite3_step(s) == SQLITE_DONE
               ? SQLITE_OK
               : sqlite3_errcode(ascolto_db_sqlite(db));
    }
    sqlite3_finalize(s);
  }
  free(copy);
  return rc;
}
static int absolute_path(const char *path, char *out, size_t cap) {
  char full[4096], parent[4096], resolved[4096];
  if (path[0] == '/')
    snprintf(full, sizeof(full), "%s", path);
  else {
    if (!getcwd(full, sizeof(full)))
      return -1;
    size_t n = strlen(full);
    if (snprintf(full + n, sizeof(full) - n, "/%s", path) >=
        (int)(sizeof(full) - n))
      return -1;
  }
  snprintf(parent, sizeof(parent), "%s", full);
  char *slash = strrchr(parent, '/');
  if (!slash)
    return -1;
  *slash = 0;
  if (!realpath(*parent ? parent : "/", resolved))
    return -1;
  return snprintf(out, cap, "%s/%s", resolved, strrchr(full, '/') + 1) >=
                 (int)cap
             ? -1
             : 0;
}
static int artifact(ascolto_db_t *db, int64_t session, const char *kind,
                    const char *path, const char *state) {
  char absolute[4096];
  if (absolute_path(path, absolute, sizeof(absolute)))
    return SQLITE_CANTOPEN;
  ascolto_db_artifact_t value = {.session_id = session,
                                 .kind = kind,
                                 .path = absolute,
                                 .state = state,
                                 .created_at_ms = ascolto_db_now_ms()};
  return ascolto_db_artifact_put(db, &value);
}
static int close_export(FILE *file, const char *temporary, const char *target) {
  int result = fflush(file);
  if (!result)
    result = fsync(fileno(file));
  if (fclose(file))
    result = -1;
  if (!result)
    result = rename(temporary, target);
  if (!result) {
    char parent[4096];
    snprintf(parent, sizeof(parent), "%s", target);
    char *slash = strrchr(parent, '/');
    if (slash) {
      *slash = 0;
      int d = open(parent, O_RDONLY);
      if (d < 0)
        result = -1;
      else {
        result = fsync(d);
        close(d);
      }
    }
  }
  if (result)
    unlink(temporary);
  return result;
}
typedef struct {
  int64_t offset_ms;
  char link[4096];
} call_image_t;
/* Paths inside the transcript's folder become relative links, so the folder
 * can move; anything else keeps its absolute path. */
static int load_call_images(sqlite3 *sql, int64_t session, const char *md,
                            call_image_t **out, size_t *count) {
  *out = NULL;
  *count = 0;
  /* Compared after resolving links: /tmp and /private/tmp are one folder. */
  char folder[4096] = "", parent[4096];
  snprintf(parent, sizeof(parent), "%s", md);
  char *slash = strrchr(parent, '/');
  if (slash) {
    *slash = 0;
    if (realpath(*parent ? parent : "/", folder))
      strncat(folder, "/", sizeof(folder) - strlen(folder) - 1);
    else
      folder[0] = 0;
  }
  size_t folder_length = strlen(folder);
  sqlite3_stmt *query = NULL;
  int rc = sqlite3_prepare_v2(sql,
                              "SELECT offset_ms,path FROM call_images WHERE "
                              "session_id=? ORDER BY offset_ms,id",
                              -1, &query, NULL);
  if (rc)
    return rc;
  sqlite3_bind_int64(query, 1, session);
  size_t capacity = 0;
  int step;
  while ((step = sqlite3_step(query)) == SQLITE_ROW) {
    if (*count == capacity) {
      capacity = capacity ? capacity * 2 : 8;
      call_image_t *grown = realloc(*out, capacity * sizeof(**out));
      if (!grown) {
        rc = SQLITE_NOMEM;
        break;
      }
      *out = grown;
    }
    const char *path = (const char *)sqlite3_column_text(query, 1);
    char resolved[4096];
    if (realpath(path, resolved))
      path = resolved;
    call_image_t *image = &(*out)[(*count)++];
    image->offset_ms = sqlite3_column_int64(query, 0);
    if (folder_length && !strncmp(path, folder, folder_length))
      path += folder_length;
    if (strlen(path) >= sizeof(image->link)) { rc = SQLITE_TOOBIG; break; }
    memcpy(image->link, path, strlen(path) + 1);
  }
  if (!rc && step != SQLITE_DONE)
    rc = sqlite3_errcode(sql);
  sqlite3_finalize(query);
  if (rc) {
    free(*out);
    *out = NULL;
    *count = 0;
  }
  return rc;
}
static void write_image_line(FILE *markdown, const call_image_t *image,
                             bool linux_format) {
  int64_t seconds = image->offset_ms / 1000;
  fprintf(markdown, "%s![%02lld:%02lld:%02lld", linux_format ? "" : "- ",
          (long long)(seconds / 3600), (long long)(seconds / 60 % 60), (long long)(seconds % 60));
  if (image->offset_ms % 1000)
    fprintf(markdown, ".%03d", (int)(image->offset_ms % 1000));
  fprintf(markdown, "](<%s>)\n%s", image->link, linux_format ? "\n" : "");
}

static int register_aux_file(sqlite3 *sql, int64_t session, const char *kind,
                             const char *path, const struct stat *info) {
  sqlite3_stmt *q = NULL;
  int rc = sqlite3_prepare_v2(sql, "INSERT INTO call_aux_files VALUES(?,?,?,?,?) "
      "ON CONFLICT(session_id,kind) DO UPDATE SET path=excluded.path,device=excluded.device,inode=excluded.inode",
      -1, &q, NULL);
  if (!rc) {
    sqlite3_bind_int64(q, 1, session);
    sqlite3_bind_text(q, 2, kind, -1, SQLITE_STATIC);
    sqlite3_bind_text(q, 3, path, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(q, 4, (sqlite3_int64)info->st_dev);
    sqlite3_bind_int64(q, 5, (sqlite3_int64)info->st_ino);
    if (sqlite3_step(q) != SQLITE_DONE) rc = sqlite3_errcode(sql);
  }
  sqlite3_finalize(q);
  return rc;
}

static void unlink_same_file(const char *path, const struct stat *original) {
  struct stat current;
  if (!lstat(path, &current) && current.st_dev == original->st_dev &&
      current.st_ino == original->st_ino) unlink(path);
}

typedef struct {
  char path[4200];
  struct stat identity;
} created_history_t;

/* Reuse the registered inode. A replacement at a familiar name stays untouched. */
static int edit_history_target(sqlite3 *sql, int64_t session, const char *md,
                               char *path, size_t cap, int *fd, created_history_t *created) {
  sqlite3_stmt *q = NULL;
  int rc = sqlite3_prepare_v2(sql, "SELECT path,device,inode FROM call_aux_files "
      "WHERE session_id=? AND kind='edit_history'", -1, &q, NULL);
  if (rc) return rc;
  sqlite3_bind_int64(q, 1, session);
  int step = sqlite3_step(q);
  if (step == SQLITE_ROW) {
    const char *old = (const char *)sqlite3_column_text(q, 0);
    const char *slash = strrchr(md, '/'), *old_slash = strrchr(old, '/');
    if (slash && old_slash && slash-md == old_slash-old &&
        !strncmp(md, old, (size_t)(slash-md))) {
      int existing = open(old, O_WRONLY | O_NONBLOCK | O_NOFOLLOW);
      struct stat st;
      if (existing >= 0 && !fstat(existing, &st) && S_ISREG(st.st_mode) &&
          sqlite3_column_int64(q, 1) == (sqlite3_int64)st.st_dev &&
          sqlite3_column_int64(q, 2) == (sqlite3_int64)st.st_ino) {
        if (snprintf(path, cap, "%s", old) >= (int)cap) rc = SQLITE_TOOBIG;
        else if (ftruncate(existing, 0)) rc = SQLITE_IOERR;
        else *fd = existing;
      }
      if (existing >= 0 && existing != *fd) close(existing);
    }
  } else if (step != SQLITE_DONE) rc = sqlite3_errcode(sql);
  sqlite3_finalize(q);
  if (rc || *fd >= 0) return rc;
  const char *suffix = strrchr(md, '.');
  int stem = suffix && !strchr(suffix, '/') ? (int)(suffix-md) : (int)strlen(md);
  if (snprintf(path, cap, "%.*s-edits.jsonl", stem, md) >= (int)cap) return SQLITE_TOOBIG;
  *fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (*fd < 0 && errno == EEXIST) {
    if (snprintf(path, cap, "%.*s-edits-XXXXXX.jsonl", stem, md) >= (int)cap) return SQLITE_TOOBIG;
    *fd = mkstemps(path, 6);
  }
  if (*fd < 0) return SQLITE_CANTOPEN;
  if (fstat(*fd, &created->identity)) { close(*fd); return SQLITE_IOERR; }
  memcpy(created->path, path, strlen(path) + 1);
  return SQLITE_OK;
}

static int write_edit_history(sqlite3 *sql, int64_t session, const char *md, FILE *events, created_history_t *created) {
  char path[4200] = "";
  sqlite3_stmt *query = NULL;
  int rc = sqlite3_prepare_v2(
      sql,
      "SELECT json_object('event','edit','start_ms',u.start_ms,'end_ms',"
      "u.end_ms,'channel',u.channel,'field',e.field,'before',e.before_value,"
      "'after',e.after_value,'author',e.author,'at_ms',e.at_ms) FROM "
      "utterance_edits e JOIN utterances u ON u.id=e.utterance_id WHERE "
      "e.session_id=? ORDER BY e.id",
      -1, &query, NULL);
  if (rc) return rc;
  sqlite3_bind_int64(query, 1, session);
  FILE *file = NULL;
  int step;
  while ((step = sqlite3_step(query)) == SQLITE_ROW) {
    if (!file) {
      int fd = -1;
      rc = edit_history_target(sql, session, md, path, sizeof(path), &fd, created);
      if (rc) break;
      if (!(file = fdopen(fd, "w"))) {
        close(fd);
        rc = SQLITE_IOERR;
        break;
      }
    }
    fprintf(file, "%s\n", sqlite3_column_text(query, 0));
    fprintf(events, "%s\n", sqlite3_column_text(query, 0));
  }
  if (!rc && step != SQLITE_DONE) rc = sqlite3_errcode(sql);
  sqlite3_finalize(query);
  if (file) {
    struct stat info;
    if (!rc && (ferror(file) || fflush(file) || fsync(fileno(file)) || fstat(fileno(file), &info)))
      rc = SQLITE_IOERR;
    if (fclose(file) && !rc) rc = SQLITE_IOERR;
    if (!rc) rc = register_aux_file(sql, session, "edit_history", path, &info);
  }
  return rc;
}
static int query_step(sqlite3_stmt *query, bool allow_done) {
  int step = sqlite3_step(query);
  return step == SQLITE_ROW || (allow_done && step == SQLITE_DONE) ? step
                                                                   : -step;
}

int ascolto_storage_publish(ascolto_db_t *db, int64_t session) {
  sqlite3 *sql = ascolto_db_sqlite(db);
  int rc = ascolto_db_begin(db);
  if (rc)
    return rc;
  sqlite3_stmt *query = NULL;
  int64_t revision = 0;
  bool linux_format = false, imported = false;
  char md[4096] = "", jsonl[4096] = "";
  rc = sqlite3_prepare_v2(
      sql, "SELECT o.revision,s.legacy_source IS NOT NULL FROM export_outbox o "
           "JOIN sessions s ON s.id=o.session_id WHERE o.session_id=?", -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step = query_step(query, true);
    if (step == SQLITE_ROW) {
      revision = sqlite3_column_int64(query, 0);
      imported = sqlite3_column_int(query, 1);
    } else if (step < 0)
      rc = -step;
  }
  sqlite3_finalize(query);
  query = NULL;
  if (rc || !revision) {
    ascolto_db_rollback(db);
    return rc;
  }
  if (imported) {
    /* The importer owns the distinction between original files and edited copies. */
    ascolto_db_rollback(db);
    char id[32];
    snprintf(id, sizeof(id), "%lld", (long long)session);
    return run_storage_worker(sqlite3_db_filename(sql, "main"), "publish",
                              "--session-id", id) ? SQLITE_IOERR : SQLITE_OK;
  }
  rc = sqlite3_prepare_v2(sql,
                          "SELECT kind,path FROM artifacts WHERE session_id=? "
                          "AND recap_job_id IS NULL AND kind IN ('transcript_md','transcript_jsonl') ORDER BY id",
                          -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step;
    while ((step = query_step(query, true)) == SQLITE_ROW) {
      char *destination =
          !strcmp((const char *)sqlite3_column_text(query, 0), "transcript_md")
              ? md
              : jsonl;
      const char *path = (const char *)sqlite3_column_text(query, 1);
      if (!path || strlen(path) >= sizeof(md)) {
        rc = SQLITE_TOOBIG;
        break;
      }
      snprintf(destination, sizeof(md), "%s", path);
    }
    if (!rc && step < 0)
      rc = -step;
  }
  sqlite3_finalize(query);
  query = NULL;
  char mt[4200], jt[4200];
  snprintf(mt, sizeof(mt), "%s.XXXXXX", md);
  snprintf(jt, sizeof(jt), "%s.XXXXXX", jsonl);
  int mf = -1, jf = -1;
  if (!rc && *md && *jsonl) {
    mf = mkstemp(mt);
    jf = mkstemp(jt);
  }
  if (mf < 0 || jf < 0) {
    if (mf >= 0)
      close(mf);
    if (jf >= 0)
      close(jf);
    unlink(mt);
    unlink(jt);
    ascolto_db_rollback(db);
    return rc ? rc : SQLITE_IOERR;
  }
  FILE *markdown = fdopen(mf, "w"), *events = fdopen(jf, "w");
  if (!markdown || !events) {
    if (markdown)
      fclose(markdown);
    else
      close(mf);
    if (events)
      fclose(events);
    else
      close(jf);
    unlink(mt);
    unlink(jt);
    ascolto_db_rollback(db);
    return SQLITE_IOERR;
  }
  fprintf(markdown, "# Call transcript\n\n");
  rc = sqlite3_prepare_v2(
      sql,
      "SELECT "
      "json_patch(metadata_json,json_object('event','session_start','edit_history_embedded',1,'started_"
      "at_ms',started_at_ms,'capture_backend',capture_backend,'window_title',coalesce(call_title,''),'calendar_"
      "title',coalesce(meeting_title,''))),capture_backend FROM sessions WHERE "
      "id=?",
      -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step = query_step(query, false);
    if (step == SQLITE_ROW) {
      fprintf(events, "%s\n", sqlite3_column_text(query, 0));
      linux_format =
          !strcmp((const char *)sqlite3_column_text(query, 1), "pipewire");
    } else
      rc = step < 0 ? -step : SQLITE_NOTFOUND;
  }
  sqlite3_finalize(query);
  query = NULL;
  if (!rc)
    rc = sqlite3_prepare_v2(
        sql,
        "SELECT "
        "json_extract(metadata_json,'$.calendar_organizer'),json_extract("
        "metadata_json,'$.attendees'),json_extract(metadata_json,'$.calendar_"
        "notes'),call_title,meeting_title,source_app FROM sessions WHERE id=?",
        -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step = query_step(query, false);
    if (step == SQLITE_ROW) {
      const char *labels[] = {"Organizer",        "Invited attendees",
                              "Agenda",           "Call title",
                              "Calendar meeting", "Input application"};
      for (int index = 0; index < 6; index++) {
        const char *value = (const char *)sqlite3_column_text(query, index);
        if (value && *value)
          fprintf(markdown, "- **%s**: %s\n", labels[index], value);
      }
      fprintf(markdown, "\n");
    } else
      rc = step < 0 ? -step : SQLITE_NOTFOUND;
  }
  sqlite3_finalize(query);
  query = NULL;
  /* Call images sit between the turns at their offset, as relative links. */
  call_image_t *images = NULL;
  size_t image_count = 0, image_next = 0;
  if (!rc)
    rc = load_call_images(sql, session, md, &images, &image_count);
  if (!rc)
    rc = sqlite3_prepare_v2(
        sql,
        "SELECT "
        "u.start_ms,u.end_ms,coalesce(sp.label,u.channel),u.channel,u.text,"
        "json_patch(u.metadata_json,json_object('event','utterance','channel',"
        "u.channel,'speaker',coalesce(sp.label,u.channel),'start_s',u.start_ms/"
        "1000.0,'end_s',u.end_ms/1000.0,'start_sec',u.start_ms/"
        "1000.0,'end_sec',u.end_ms/"
        "1000.0,'text',u.text,'language',coalesce(u.language,''),'source_app',"
        "coalesce(u.source_app,''),'source_id','db:'||u.session_id||':'||u.id))"
        " FROM utterances u LEFT JOIN speakers sp "
        "ON sp.id=u.speaker_id WHERE u.session_id=? ORDER BY u.start_ms,u.id",
        -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step;
    while ((step = query_step(query, true)) == SQLITE_ROW) {
      int start = sqlite3_column_int(query, 0) / 1000,
          end = sqlite3_column_int(query, 1) / 1000;
      while (image_next < image_count &&
             images[image_next].offset_ms <= sqlite3_column_int64(query, 0))
        write_image_line(markdown, &images[image_next++], linux_format);
      if (linux_format)
        fprintf(markdown, "**[%02d:%02d - %02d:%02d] [%s]**: %s\n\n",
                start / 60, start % 60, end / 60, end % 60,
                sqlite3_column_text(query, 2), sqlite3_column_text(query, 4));
      else
        fprintf(markdown,
                "- **[%02d:%02d - %02d:%02d] %s** *(channel %s)*: %s\n",
                start / 60, start % 60, end / 60, end % 60,
                sqlite3_column_text(query, 2), sqlite3_column_text(query, 3),
                sqlite3_column_text(query, 4));
      fprintf(events, "%s\n", sqlite3_column_text(query, 5));
    }
    if (step < 0)
      rc = -step;
  }
  sqlite3_finalize(query);
  query = NULL;
  while (!rc && image_next < image_count)
    write_image_line(markdown, &images[image_next++], linux_format);
  free(images);
  created_history_t created = {0};
  if (!rc) rc = write_edit_history(sql, session, md, events, &created);
  if (!rc)
    rc = sqlite3_prepare_v2(
        sql,
        "SELECT json_patch(metadata_json,json_object('event','session_end')) "
        "FROM sessions WHERE id=? AND state IN ('completed','failed')",
        -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step = query_step(query, true);
    if (step == SQLITE_ROW) {
      fprintf(events, "%s\n", sqlite3_column_text(query, 0));
    } else if (step < 0)
      rc = -step;
  }
  sqlite3_finalize(query);
  if (ferror(markdown) || ferror(events))
    rc = SQLITE_IOERR;
  if (rc) {
    fclose(markdown);
    fclose(events);
    unlink(mt);
    unlink(jt);
  } else {
    if (close_export(markdown, mt, md))
      rc = SQLITE_IOERR;
    if (close_export(events, jt, jsonl))
      rc = SQLITE_IOERR;
  }
  if (!rc) {
    rc = sqlite3_prepare_v2(sql, "UPDATE artifacts SET state='ready',sha256=NULL "
                                 "WHERE session_id=?1 AND path IN (?2,?3) AND recap_job_id IS NULL",
                            -1, &query, NULL);
    if (!rc) {
      sqlite3_bind_int64(query, 1, session);
      sqlite3_bind_text(query, 2, md, -1, SQLITE_TRANSIENT);
      sqlite3_bind_text(query, 3, jsonl, -1, SQLITE_TRANSIENT);
      if (sqlite3_step(query) != SQLITE_DONE)
        rc = sqlite3_errcode(sql);
      else if (sqlite3_changes(sql) != 2)
        rc = SQLITE_CONSTRAINT;
    }
    sqlite3_finalize(query);
  }
  if (!rc)
    rc = ascolto_db_export_ack(db, session, revision);
  if (!rc)
    rc = ascolto_db_commit(db);
  if (rc) {
    if (*created.path) unlink_same_file(created.path, &created.identity);
    ascolto_db_rollback(db);
  }
  return rc;
}
int ascolto_storage_session(const char *config,
                            const ascolto_db_session_t *values, const char *md,
                            const char *jsonl, int64_t *session) {
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  rc = ascolto_db_begin(db);
  if (!rc)
    rc = ascolto_db_session_create(db, values, session);
  if (!rc)
    rc = artifact(db, *session, "transcript_md", md, "pending");
  if (!rc)
    rc = artifact(db, *session, "transcript_jsonl", jsonl, "pending");
  if (!rc)
    rc = ascolto_db_commit(db);
  if (rc)
    ascolto_db_rollback(db);
  if (!rc)
    rc = ascolto_storage_publish(db, *session);
  ascolto_db_close(db);
  return rc;
}
int ascolto_storage_session_title(const char *config, int64_t session,
                                  const char *title) {
  if (!session || !title || !*title)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3_stmt *q = NULL;
  rc = sqlite3_prepare_v2(ascolto_db_sqlite(db),
                          "UPDATE sessions SET call_title=?2 WHERE id=?1", -1,
                          &q, NULL);
  if (!rc) {
    sqlite3_bind_int64(q, 1, session);
    sqlite3_bind_text(q, 2, title, -1, SQLITE_TRANSIENT);
    int step = sqlite3_step(q);
    if (step != SQLITE_DONE)
      rc = sqlite3_errcode(ascolto_db_sqlite(db));
    else if (!sqlite3_changes(ascolto_db_sqlite(db)))
      rc = SQLITE_NOTFOUND;
  }
  sqlite3_finalize(q);
  ascolto_db_close(db);
  return rc;
}
static int64_t speaker_row(sqlite3 *db, int64_t session, const char *channel,
                           const char *label) {
  sqlite3_stmt *query = NULL;
  int64_t id = 0;
  if (sqlite3_prepare_v2(
          db, "SELECT id FROM speakers WHERE session_id=?1 AND channel=?2"
              " AND label=?3",
          -1, &query, NULL) != SQLITE_OK)
    return 0;
  sqlite3_bind_int64(query, 1, session);
  sqlite3_bind_text(query, 2, channel, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(query, 3, label, -1, SQLITE_TRANSIENT);
  if (sqlite3_step(query) == SQLITE_ROW)
    id = sqlite3_column_int64(query, 0);
  sqlite3_finalize(query);
  return id;
}

static int finish_write(ascolto_db_t *db, int64_t session, int rc);
int ascolto_storage_speaker_rename(const char *config, int64_t session,
                                    const char *channel, const char *label,
                                    const char *new_label,
                                    const char *merge_into) {
  if (!session || !channel || !*channel || !label || !*label)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3 *sql = ascolto_db_sqlite(db);
  rc = ascolto_db_begin(db);
  int64_t source = rc ? 0 : speaker_row(sql, session, channel, label);
  if (!rc && !source)
    rc = SQLITE_NOTFOUND;
  sqlite3_stmt *query = NULL;
  if (!rc && merge_into && *merge_into) {
    int64_t target = speaker_row(sql, session, channel, merge_into);
    if (!target)
      rc = SQLITE_NOTFOUND;
    else if (target != source) {
      rc = sqlite3_prepare_v2(
          sql,
          "UPDATE utterances SET speaker_id=?1 WHERE speaker_id=?2"
          " AND session_id=?3 AND channel=?4",
          -1, &query, NULL);
      if (!rc) {
        sqlite3_bind_int64(query, 1, target);
        sqlite3_bind_int64(query, 2, source);
        sqlite3_bind_int64(query, 3, session);
        sqlite3_bind_text(query, 4, channel, -1, SQLITE_TRANSIENT);
        if (sqlite3_step(query) != SQLITE_DONE)
          rc = sqlite3_errcode(sql);
      }
      sqlite3_finalize(query);
      query = NULL;
      if (!rc) {
        rc = sqlite3_prepare_v2(
            sql, "DELETE FROM speakers WHERE id=?1", -1, &query, NULL);
        if (!rc) {
          sqlite3_bind_int64(query, 1, source);
          if (sqlite3_step(query) != SQLITE_DONE)
            rc = sqlite3_errcode(sql);
        }
        sqlite3_finalize(query);
        query = NULL;
      }
    }
  } else if (!rc) {
    if (!new_label || !*new_label)
      rc = SQLITE_MISUSE;
    else {
      rc = sqlite3_prepare_v2(
          sql, "UPDATE speakers SET label=?2 WHERE id=?1", -1, &query, NULL);
      if (!rc) {
        sqlite3_bind_int64(query, 1, source);
        sqlite3_bind_text(query, 2, new_label, -1, SQLITE_TRANSIENT);
        if (sqlite3_step(query) != SQLITE_DONE)
          rc = sqlite3_errcode(sql);
      }
      sqlite3_finalize(query);
      query = NULL;
    }
  }
  /* The rename belongs to the call's durable output as much as to the rows: the
     Markdown, JSONL and later recap input must be republished from it. */
  return finish_write(db, session, rc);
}

/* Ends a write: commits, then republishes the call's exports. A publish
 * failure keeps the durable outbox request for the next publisher. */
static int finish_write(ascolto_db_t *db, int64_t session, int rc) {
  if (!rc)
    rc = ascolto_db_export_queue(db, session);
  if (!rc)
    rc = ascolto_db_commit(db);
  else
    ascolto_db_rollback(db);
  if (!rc) {
    /* A committed edit survives an unavailable export volume. Recovery and the
       next recap retry the outbox before reading any transcript. */
    if (ascolto_storage_publish(db, session))
      fprintf(stderr, "[storage] Edit saved; transcript export is pending.\n");
  }
  ascolto_db_close(db);
  return rc;
}
static int64_t scalar_int(sqlite3 *sql, const char *text, int64_t value) {
  sqlite3_stmt *query = NULL;
  int64_t result = 0;
  if (!sqlite3_prepare_v2(sql, text, -1, &query, NULL)) {
    sqlite3_bind_int64(query, 1, value);
    if (sqlite3_step(query) == SQLITE_ROW)
      result = sqlite3_column_int64(query, 0);
  }
  sqlite3_finalize(query);
  return result;
}
static int copy_file(const char *from, const char *to, struct stat *identity) {
  int in = open(from, O_RDONLY);
  if (in < 0)
    return -1;
  int out = open(to, O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (out < 0) {
    close(in);
    return -1;
  }
  if (fstat(out, identity)) {
    close(in);
    close(out);
    return -1;
  }
  char buffer[65536];
  ssize_t n;
  int result = 0;
  while ((n = read(in, buffer, sizeof(buffer))) != 0) {
    if (n < 0) {
      if (errno == EINTR)
        continue;
      result = -1;
      break;
    }
    for (ssize_t done = 0; done < n;) {
      ssize_t w = write(out, buffer + done, (size_t)(n - done));
      if (w < 0) {
        if (errno == EINTR)
          continue;
        result = -1;
        break;
      }
      done += w;
    }
    if (result)
      break;
  }
  if (!result && fsync(out))
    result = -1;
  close(in);
  if (close(out))
    result = -1;
  if (result)
    unlink_same_file(to, identity);
  return result;
}
int ascolto_storage_image_add(const char *config, int64_t session,
                              const char *source_path, int64_t offset_ms,
                              const char *source, int64_t captured_at_ms,
                              int64_t *image) {
  if (image)
    *image = 0;
  if (!session || !source_path || !*source_path || !source || !*source)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3 *sql = ascolto_db_sqlite(db);
  if (scalar_int(sql, "SELECT legacy_source IS NOT NULL AND NOT EXISTS(SELECT 1 FROM artifacts "
                      "WHERE session_id=?1 AND kind='transcript_md' AND external_source=0) "
                      "FROM sessions WHERE id=?1", session)) {
    char id[32];
    snprintf(id, sizeof(id), "%lld", (long long)session);
    if (run_storage_worker(config, "prepare-import-edit", "--session-id", id)) {
      ascolto_db_close(db);
      return SQLITE_CANTOPEN;
    }
  }
  char folder[4096] = "";
  sqlite3_stmt *query = NULL;
  rc = ascolto_db_begin(db);
  if (!rc) rc = sqlite3_prepare_v2(sql,
          "SELECT path FROM artifacts WHERE session_id=? AND kind='transcript_md' "
          "AND external_source=0 ORDER BY id DESC LIMIT 1", -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    int step = sqlite3_step(query);
    if (step != SQLITE_ROW) rc = step == SQLITE_DONE ? SQLITE_NOTFOUND : sqlite3_errcode(sql);
    else if (snprintf(folder, sizeof(folder), "%s", sqlite3_column_text(query, 0)) >= (int)sizeof(folder))
      rc = SQLITE_TOOBIG;
  }
  sqlite3_finalize(query);
  char *slash = strrchr(folder, '/');
  if (!rc && (!slash || (size_t)(slash-folder) + sizeof("/Screenshots") > sizeof(folder))) rc = SQLITE_TOOBIG;
  bool created_directory = false;
  if (!rc) {
    strcpy(slash, "/Screenshots");
    struct stat directory;
    if (!mkdir(folder, 0700)) {
      created_directory = true;
      rc = lstat(folder, &directory) ? SQLITE_IOERR : register_aux_file(sql, session, "image_directory", folder, &directory);
    }
    else if (errno != EEXIST || lstat(folder, &directory) || !S_ISDIR(directory.st_mode)) rc = SQLITE_CANTOPEN;
  }
  if (rc) {
    if (created_directory) rmdir(folder);
    ascolto_db_close(db);
    return rc;
  }
  const char *name = strrchr(source_path, '/');
  name = name ? name + 1 : source_path;
  char stem[1024], extension[64] = "";
  snprintf(stem, sizeof(stem), "%s", *name ? name : "image");
  char *dot = strrchr(stem, '.');
  if (dot && dot != stem && strlen(dot) < sizeof(extension)) {
    snprintf(extension, sizeof(extension), "%s", dot);
    *dot = 0;
  }
  char target[4096 + 1200];
  struct stat copy_identity;
  int copied = -1;
  for (int attempt = 1; attempt < 1000 && copied; attempt++) {
    if (attempt == 1)
      snprintf(target, sizeof(target), "%s/%s%s", folder, stem, extension);
    else
      snprintf(target, sizeof(target), "%s/%s %d%s", folder, stem, attempt,
               extension);
    copied = copy_file(source_path, target, &copy_identity);
    if (copied && errno != EEXIST)
      break;
  }
  if (copied) {
    if (created_directory) rmdir(folder);
    ascolto_db_close(db);
    return SQLITE_CANTOPEN;
  }
  int64_t inserted_id = 0;
  rc = sqlite3_prepare_v2(
        sql,
        "INSERT INTO call_images(session_id,path,offset_ms,source,"
        "captured_at_ms,created_at_ms) VALUES(?,?,?,?,?,?)",
        -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, session);
    sqlite3_bind_text(query, 2, target, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(query, 3, offset_ms > 0 ? offset_ms : 0);
    sqlite3_bind_text(query, 4, source, -1, SQLITE_TRANSIENT);
    if (captured_at_ms > 0)
      sqlite3_bind_int64(query, 5, captured_at_ms);
    else
      sqlite3_bind_null(query, 5);
    sqlite3_bind_int64(query, 6, ascolto_db_now_ms());
    if (sqlite3_step(query) != SQLITE_DONE)
      rc = sqlite3_errcode(sql);
    else
      inserted_id = sqlite3_last_insert_rowid(sql);
  }
  sqlite3_finalize(query);
  rc = finish_write(db, session, rc);
  if (rc) {
    unlink_same_file(target, &copy_identity);
    if (created_directory) rmdir(folder);
  } else if (image) *image = inserted_id;
  return rc;
}
int ascolto_storage_image_move(const char *config, int64_t image,
                               int64_t offset_ms) {
  if (!image)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3 *sql = ascolto_db_sqlite(db);
  int64_t session =
      scalar_int(sql, "SELECT session_id FROM call_images WHERE id=?", image);
  if (!session) {
    ascolto_db_close(db);
    return SQLITE_NOTFOUND;
  }
  rc = ascolto_db_begin(db);
  sqlite3_stmt *query = NULL;
  if (!rc)
    rc = sqlite3_prepare_v2(sql, "UPDATE call_images SET offset_ms=? WHERE id=?",
                            -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, offset_ms > 0 ? offset_ms : 0);
    sqlite3_bind_int64(query, 2, image);
    if (sqlite3_step(query) != SQLITE_DONE)
      rc = sqlite3_errcode(sql);
  }
  sqlite3_finalize(query);
  return finish_write(db, session, rc);
}
int ascolto_storage_image_remove(const char *config, int64_t image) {
  if (!image)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3 *sql = ascolto_db_sqlite(db);
  char path[4096] = "";
  int64_t session = 0;
  sqlite3_stmt *query = NULL;
  rc = ascolto_db_begin(db);
  if (!rc)
    rc = sqlite3_prepare_v2(sql, "SELECT i.session_id,CASE WHEN NOT i.external_source AND "
        "NOT EXISTS(SELECT 1 FROM call_images other WHERE other.id<>i.id AND other.path=i.path) "
        "THEN i.path END FROM call_images i WHERE i.id=?", -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, image);
    int step = sqlite3_step(query);
    if (step != SQLITE_ROW)
      rc = step == SQLITE_DONE ? SQLITE_NOTFOUND : sqlite3_errcode(sql);
    else {
      session = sqlite3_column_int64(query, 0);
      if (sqlite3_column_type(query, 1) != SQLITE_NULL) {
        size_t length = (size_t)sqlite3_column_bytes(query, 1);
        if (length >= sizeof(path)) rc = SQLITE_TOOBIG;
        else memcpy(path, sqlite3_column_text(query, 1), length + 1);
      }
    }
  }
  sqlite3_finalize(query);
  query = NULL;
  if (!rc)
    rc = sqlite3_prepare_v2(sql, "DELETE FROM call_images WHERE id=?", -1,
                            &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, image);
    if (sqlite3_step(query) != SQLITE_DONE)
      rc = sqlite3_errcode(sql);
  }
  sqlite3_finalize(query);
  rc = finish_write(db, session, rc);
  /* The copy goes only after the row: a failed delete keeps both. */
  if (!rc && *path)
    unlink(path);
  return rc;
}
static int record_edit(sqlite3 *sql, int64_t utterance, int64_t session,
                       const char *field, const char *before,
                       const char *after, const char *author) {
  sqlite3_stmt *query = NULL;
  int rc = sqlite3_prepare_v2(
      sql,
      "INSERT INTO utterance_edits(utterance_id,session_id,field,before_value,"
      "after_value,author,at_ms) VALUES(?,?,?,?,?,?,?)",
      -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, utterance);
    sqlite3_bind_int64(query, 2, session);
    sqlite3_bind_text(query, 3, field, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(query, 4, before, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(query, 5, after, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(query, 6, author, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(query, 7, ascolto_db_now_ms());
    if (sqlite3_step(query) != SQLITE_DONE)
      rc = sqlite3_errcode(sql);
  }
  sqlite3_finalize(query);
  return rc;
}
static bool blank(const char *text) {
  for (; text && *text; text++)
    if (*text != ' ' && *text != '\t' && *text != '\n' && *text != '\r')
      return false;
  return true;
}
int ascolto_storage_utterance_text(const char *config, int64_t utterance,
                                   const char *text, const char *author) {
  if (!utterance || blank(text) || !author || !*author)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3 *sql = ascolto_db_sqlite(db);
  rc = ascolto_db_begin(db);
  sqlite3_stmt *query = NULL;
  int64_t session = 0;
  char *before = NULL;
  if (!rc)
    rc = sqlite3_prepare_v2(sql,
                            "SELECT session_id,text FROM utterances WHERE id=?",
                            -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, utterance);
    if (sqlite3_step(query) == SQLITE_ROW) {
      session = sqlite3_column_int64(query, 0);
      before = strdup((const char *)sqlite3_column_text(query, 1));
    } else
      rc = SQLITE_NOTFOUND;
  }
  sqlite3_finalize(query);
  query = NULL;
  if (!rc && !before)
    rc = SQLITE_NOMEM;
  if (!rc && !strcmp(before, text)) {
    free(before);
    ascolto_db_rollback(db);
    ascolto_db_close(db);
    return 0;
  }
  if (!rc)
    rc = record_edit(sql, utterance, session, "text", before, text, author);
  if (!rc)
    rc = sqlite3_prepare_v2(sql, "UPDATE utterances SET text=? WHERE id=?", -1,
                            &query, NULL);
  if (!rc) {
    sqlite3_bind_text(query, 1, text, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(query, 2, utterance);
    if (sqlite3_step(query) != SQLITE_DONE)
      rc = sqlite3_errcode(sql);
  }
  sqlite3_finalize(query);
  free(before);
  if (!session) {
    ascolto_db_rollback(db);
    ascolto_db_close(db);
    return rc ? rc : SQLITE_NOTFOUND;
  }
  return finish_write(db, session, rc);
}
int ascolto_storage_utterance_speaker(const char *config, int64_t utterance,
                                      const char *label, const char *author,
                                      char *created_label, size_t capacity) {
  if (created_label && capacity)
    *created_label = 0;
  if (!utterance || !author || !*author)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3 *sql = ascolto_db_sqlite(db);
  rc = ascolto_db_begin(db);
  sqlite3_stmt *query = NULL;
  int64_t session = 0, current = 0;
  char channel[8] = "", before[512] = "";
  if (!rc)
    rc = sqlite3_prepare_v2(
        sql,
        "SELECT u.session_id,u.channel,coalesce(u.speaker_id,0),"
        "coalesce(sp.label,u.channel) FROM utterances u LEFT JOIN speakers sp "
        "ON sp.id=u.speaker_id WHERE u.id=?",
        -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, utterance);
    if (sqlite3_step(query) == SQLITE_ROW) {
      session = sqlite3_column_int64(query, 0);
      snprintf(channel, sizeof(channel), "%s",
               (const char *)sqlite3_column_text(query, 1));
      current = sqlite3_column_int64(query, 2);
      snprintf(before, sizeof(before), "%s",
               (const char *)sqlite3_column_text(query, 3));
    } else
      rc = SQLITE_NOTFOUND;
  }
  sqlite3_finalize(query);
  query = NULL;
  char after[512] = "";
  int64_t target = 0;
  if (!rc && label && *label) {
    snprintf(after, sizeof(after), "%s", label);
    target = speaker_row(sql, session, channel, label);
  } else if (!rc) {
    /* The next free SPEAKER_n of this session and channel. */
    for (int n = 1; n < 10000; n++) {
      snprintf(after, sizeof(after), "SPEAKER_%d", n);
      if (!speaker_row(sql, session, channel, after))
        break;
    }
  }
  /* A label missing on this channel (a new speaker, or one restored from the
     history after a rename) is created here. */
  if (!rc && !target) {
    rc = sqlite3_prepare_v2(
        sql, "INSERT INTO speakers(session_id,channel,label) VALUES(?,?,?)",
        -1, &query, NULL);
    if (!rc) {
      sqlite3_bind_int64(query, 1, session);
      sqlite3_bind_text(query, 2, channel, -1, SQLITE_TRANSIENT);
      sqlite3_bind_text(query, 3, after, -1, SQLITE_TRANSIENT);
      if (sqlite3_step(query) != SQLITE_DONE)
        rc = sqlite3_errcode(sql);
      else
        target = sqlite3_last_insert_rowid(sql);
    }
    sqlite3_finalize(query);
    query = NULL;
    if (!rc && created_label && capacity)
      snprintf(created_label, capacity, "%s", after);
  }
  if (!rc && target == current) {
    ascolto_db_rollback(db);
    ascolto_db_close(db);
    return 0;
  }
  if (!rc)
    rc = record_edit(sql, utterance, session, "speaker", before, after, author);
  if (!rc)
    rc = sqlite3_prepare_v2(sql, "UPDATE utterances SET speaker_id=? WHERE id=?",
                            -1, &query, NULL);
  if (!rc) {
    sqlite3_bind_int64(query, 1, target);
    sqlite3_bind_int64(query, 2, utterance);
    if (sqlite3_step(query) != SQLITE_DONE)
      rc = sqlite3_errcode(sql);
  }
  sqlite3_finalize(query);
  if (!session) {
    ascolto_db_rollback(db);
    ascolto_db_close(db);
    return rc ? rc : SQLITE_NOTFOUND;
  }
  return finish_write(db, session, rc);
}
int ascolto_storage_session_delete(const char *config, int64_t session) {
  if (!session)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  rc = ascolto_db_begin(db);
  if (!rc)
    rc = ascolto_db_session_delete(db, session);
  if (!rc)
    rc = ascolto_db_commit(db);
  else
    ascolto_db_rollback(db);
  ascolto_db_close(db);
  return rc;
}
int ascolto_storage_state(const char *config, int64_t session,
                          const char *state, const char *metadata) {
  if (!session)
    return SQLITE_MISUSE;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  rc = ascolto_db_session_state(
      db, session, state,
      (!strcmp(state, "completed") || !strcmp(state, "failed"))
          ? ascolto_db_now_ms()
          : 0, metadata);
  if (!rc)
    rc = ascolto_storage_publish(db, session);
  ascolto_db_close(db);
  return rc;
}
int ascolto_storage_artifact(const char *config, int64_t session,
                             const char *kind, const char *path,
                             const char *state) {
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (!rc)
    rc = artifact(db, session, kind, path, state);
  ascolto_db_close(db);
  return rc;
}

static int archive_artifacts(const char *config, const char *transcript,
                             const char *const kinds[], const char *const paths[],
                             int count, const char *state) {
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3_stmt *q = NULL;
  rc = sqlite3_prepare_v2(
      ascolto_db_sqlite(db),
      "SELECT session_id FROM artifacts WHERE path=? AND kind='transcript_md'",
      -1, &q, NULL);
  int64_t session = 0;
  if (!rc) {
    char normalized[4096];
    if (absolute_path(transcript, normalized, sizeof(normalized))) {
      ascolto_db_close(db);
      sqlite3_finalize(q);
      return SQLITE_NOTFOUND;
    }
    sqlite3_bind_text(q, 1, normalized, -1, SQLITE_TRANSIENT);
    int step = sqlite3_step(q);
    if (step == SQLITE_ROW)
      session = sqlite3_column_int64(q, 0);
    else
      rc = step == SQLITE_DONE ? SQLITE_NOTFOUND : step;
  }
  sqlite3_finalize(q);
  if (!rc && session && count > 1)
    rc = ascolto_db_begin(db);
  for (int i = 0; !rc && session && i < count; i++)
    rc = artifact(db, session, kinds[i], paths[i], state);
  if (!rc && session && count == 2 && !strcmp(state, "ready")) {
    sqlite3_stmt *obsolete = NULL;
    rc = sqlite3_prepare_v2(ascolto_db_sqlite(db),
        "DELETE FROM artifacts WHERE session_id=? AND kind='audio_m4a' AND state='pending'",
        -1, &obsolete, NULL);
    if (!rc) {
      sqlite3_bind_int64(obsolete, 1, session);
      if (sqlite3_step(obsolete) != SQLITE_DONE) rc = sqlite3_errcode(ascolto_db_sqlite(db));
    }
    sqlite3_finalize(obsolete);
  }
  if (session && count > 1)
    rc = rc ? (ascolto_db_rollback(db), rc) : ascolto_db_commit(db);
  ascolto_db_close(db);
  return rc;
}

int ascolto_storage_archive(const char *config, const char *transcript,
                            const char *archive, const char *state) {
  const char *const kinds[] = {"audio_m4a"};
  const char *const paths[] = {archive};
  return archive_artifacts(config, transcript, kinds, paths, 1, state);
}

int ascolto_storage_archive_channels(const char *config, const char *transcript,
                                     const char *mic, const char *sys,
                                     const char *state) {
  const char *const kinds[] = {"audio_mic_flac", "audio_sys_flac"};
  const char *const paths[] = {mic, sys};
  return archive_artifacts(config, transcript, kinds, paths, 2, state);
}

struct ascolto_pending_turn {
  ascolto_db_utterance_t value;
  struct ascolto_pending_turn *next;
  char strings[];
};
int ascolto_storage_flush(const char *config,
                          ascolto_storage_writer_t *writer) {
  if (!writer->head && !writer->session)
    return 0;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return -rc;
  while (writer->head) {
    ascolto_pending_turn_t *next = writer->head;
    rc = ascolto_db_utterance_append(db, &next->value);
    if (rc) {
      ascolto_db_close(db);
      return -rc;
    }
    writer->head = next->next;
    if (!writer->head)
      writer->tail = NULL;
    free(next);
  }
  rc = ascolto_storage_publish(db, writer->session);
  ascolto_db_close(db);
  return rc;
}
int ascolto_storage_write(const char *config, ascolto_storage_writer_t *writer,
                          const ascolto_db_utterance_t *turn) {
  const char *values[] = {turn->channel, turn->speaker_label, turn->text,
                         turn->language, turn->source_app, turn->metadata_json};
  size_t size = sizeof(ascolto_pending_turn_t);
  for (unsigned i = 0; i < sizeof(values) / sizeof(values[0]); i++)
    if (values[i])
      size += strlen(values[i]) + 1;
  ascolto_pending_turn_t *next = calloc(1, size);
  if (!next)
    return -SQLITE_NOMEM;
  next->value = *turn;
  const char **fields[] = {&next->value.channel, &next->value.speaker_label,
                          &next->value.text, &next->value.language,
                          &next->value.source_app, &next->value.metadata_json};
  char *destination = next->strings;
  for (unsigned i = 0; i < sizeof(values) / sizeof(values[0]); i++) {
    if (!values[i])
      continue;
    size_t length = strlen(values[i]) + 1;
    memcpy(destination, values[i], length);
    *fields[i] = destination;
    destination += length;
  }
  if (writer->tail)
    writer->tail->next = next;
  else
    writer->head = next;
  writer->tail = next;
  writer->session = turn->session_id;
  return ascolto_storage_flush(config, writer);
}

char *ascolto_storage_vocabulary(const char *keywords) {
  char *copy = strdup(keywords ? keywords : ""), *json = NULL;
  size_t length = 0;
  if (!copy)
    return NULL;
  FILE *out = open_memstream(&json, &length);
  if (!out) {
    free(copy);
    return NULL;
  }
  fputc('[', out);
  bool first = true;
  char *state = NULL;
  for (char *word = strtok_r(copy, ",\n\r", &state); word;
       word = strtok_r(NULL, ",\n\r", &state)) {
    while (*word == ' ' || *word == '\t')
      word++;
    size_t size = strlen(word);
    while (size && (word[size - 1] == ' ' || word[size - 1] == '\t'))
      word[--size] = 0;
    if (!size)
      continue;
    if (!first)
      fputc(',', out);
    first = false;
    ascolto_write_json_string(out, word);
  }
  fputc(']', out);
  fclose(out);
  free(copy);
  return json;
}

static bool readable_regular_file(const char *path) {
  struct stat info;
  return path && !stat(path, &info) && S_ISREG(info.st_mode) &&
         !access(path, R_OK);
}

int ascolto_storage_latest_transcript(const char *config, char *markdown,
                                      size_t markdown_cap, char *jsonl,
                                      size_t jsonl_cap) {
  if (!markdown || !markdown_cap || !jsonl || !jsonl_cap)
    return SQLITE_MISUSE;
  markdown[0] = jsonl[0] = 0;
  ascolto_db_t *db = NULL;
  int rc = ascolto_storage_open(config, &db);
  if (rc)
    return rc;
  sqlite3_stmt *query = NULL;
  rc = sqlite3_prepare_v2(
      ascolto_db_sqlite(db),
      "SELECT a.path,(SELECT j.path FROM artifacts j WHERE "
      "j.session_id=a.session_id AND j.kind='transcript_jsonl' AND "
      "j.state='ready' ORDER BY j.id DESC LIMIT 1) "
      "FROM artifacts a JOIN sessions s ON s.id=a.session_id "
      "WHERE a.kind='transcript_md' AND a.state='ready' "
      "AND CASE WHEN json_valid(s.metadata_json) THEN "
      "coalesce(json_extract(s.metadata_json,'$.native_transcription_source_session'),0) ELSE 0 END=0 "
      "ORDER BY s.started_at_ms DESC,s.id DESC,a.id DESC",
      -1, &query, NULL);
  if (!rc) {
    int step;
    while ((step = sqlite3_step(query)) == SQLITE_ROW) {
      const char *md = (const char *)sqlite3_column_text(query, 0);
      const char *trace = (const char *)sqlite3_column_text(query, 1);
      if (!readable_regular_file(md))
        continue;
      if (strlen(md) >= markdown_cap ||
          (readable_regular_file(trace) && strlen(trace) >= jsonl_cap)) {
        rc = SQLITE_TOOBIG;
        break;
      }
      snprintf(markdown, markdown_cap, "%s", md);
      if (readable_regular_file(trace))
        snprintf(jsonl, jsonl_cap, "%s", trace);
      break;
    }
    if (step != SQLITE_ROW && step != SQLITE_DONE)
      rc = step;
  }
  sqlite3_finalize(query);
  ascolto_db_close(db);
  return rc;
}
