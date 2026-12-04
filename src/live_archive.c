#define _POSIX_C_SOURCE 200809L
#include "ascolto/live_archive.h"
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The call journal is append-only. A scratch database bounds memory use and
   keeps updates on one channel independent of equal ordinals on the other. */
static const char *column_text(sqlite3_stmt *s, int i) {
    const unsigned char *value = sqlite3_column_text(s, i);
    return value ? (const char *)value : "";
}

int ascolto_live_archive_read_until(const char *path, ascolto_live_archive_visit_t visit, void *context,
                                    bool (*cancelled)(void *), void *cancel_context) {
    if (!path || !*path || !visit) return -1;
    FILE *file = fopen(path, "rb");
    if (!file) return -1;
    sqlite3 *db = NULL;
    sqlite3_stmt *kind = NULL, *draft = NULL, *refined = NULL, *translated = NULL, *rows = NULL;
    char *line = NULL;
    size_t capacity = 0;
    int result = -1;
    int64_t segment = -1, position = 0;
    double offset = 0;
    if (sqlite3_open("", &db) != SQLITE_OK ||
        sqlite3_exec(db, "CREATE TABLE turns(segment,channel,ordinal,start,end,source,language,"
            "translation,status,refined DEFAULT 0,UNIQUE(segment,channel,ordinal));BEGIN", NULL, NULL, NULL) != SQLITE_OK)
        goto done;
    if (sqlite3_prepare_v2(db, "SELECT json_extract(?1,'$.event'),json_extract(?1,'$.start_offset_s')"
        " WHERE json_valid(?1)", -1, &kind, NULL) != SQLITE_OK ||
        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO turns(segment,channel,ordinal,start,end,source,language,translation,status)"
        " SELECT ?2,coalesce(json_extract(?1,'$.channel'),'SYS'),json_extract(?1,'$.turn'),"
        " CASE WHEN json_type(?1,'$.start_s') IN ('real','integer') THEN ?3+json_extract(?1,'$.start_s') END,"
        " CASE WHEN json_type(?1,'$.end_s') IN ('real','integer') THEN ?3+json_extract(?1,'$.end_s') END,json_extract(?1,'$.text'),"
        " json_extract(?1,'$.language'),json_extract(?1,'$.translation.text'),json_extract(?1,'$.translation.status')"
        " WHERE coalesce(json_extract(?1,'$.channel'),'SYS') IN ('MIC','SYS')", -1, &draft, NULL) != SQLITE_OK ||
        sqlite3_prepare_v2(db, "UPDATE turns SET refined=1,source=correction,"
        " translation=CASE WHEN source=correction THEN translation END,"
        " status=CASE WHEN source=correction OR status='not_requested' THEN status ELSE 'pending' END"
        " FROM (SELECT json_extract(value,'$.turn') id,json_extract(value,'$.text') correction FROM json_each(?1,'$.turns') WHERE type='object')"
        " WHERE segment=?2 AND channel=json_extract(?1,'$.channel') AND ordinal=id AND length(correction)>0",
        -1, &refined, NULL) != SQLITE_OK ||
        sqlite3_prepare_v2(db, "UPDATE turns SET translation=json_extract(?1,'$.translation.text'),"
        " status=json_extract(?1,'$.translation.status') WHERE segment=?2 AND channel=json_extract(?1,'$.channel')"
        " AND ordinal=json_extract(?1,'$.turn')", -1, &translated, NULL) != SQLITE_OK) goto done;

    ssize_t length;
    while ((length = getline(&line, &capacity, file)) >= 0) {
        if (cancelled && cancelled(cancel_context)) goto done;
        int64_t line_start = position;
        position += length;
        sqlite3_bind_text(kind, 1, line, -1, SQLITE_TRANSIENT);
        sqlite3_stmt *mutation = NULL;
        int rc = sqlite3_step(kind);
        if (rc == SQLITE_ROW) {
            const char *event = column_text(kind, 0);
            if (!strcmp(event, "live_translation_start")) {
                segment = line_start;
                offset = sqlite3_column_double(kind, 1);
            } else if (!strcmp(event, "live_translation")) mutation = draft;
            else if (!strcmp(event, "refined")) mutation = refined;
            else if (!strcmp(event, "translated")) mutation = translated;
        } else if (rc != SQLITE_DONE) goto done;
        sqlite3_reset(kind);
        if (!mutation) continue;
        sqlite3_bind_text(mutation, 1, line, -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(mutation, 2, segment);
        if (mutation == draft) sqlite3_bind_double(mutation, 3, offset);
        if (sqlite3_step(mutation) != SQLITE_DONE) goto done;
        sqlite3_reset(mutation);
    }
    if (ferror(file) || sqlite3_prepare_v2(db, "SELECT segment,ordinal,channel,start,end,source,"
        "language,CASE WHEN coalesce(status,'ok') = 'ok' THEN translation END,status,refined FROM turns ORDER BY start,rowid", -1, &rows, NULL) != SQLITE_OK)
        goto done;
    int rc;
    while ((rc = sqlite3_step(rows)) == SQLITE_ROW) {
        ascolto_live_archive_row_t row = {
            .segment = sqlite3_column_int64(rows, 0), .ordinal = (uint32_t)sqlite3_column_int64(rows, 1),
            .mic = !strcmp(column_text(rows, 2), "MIC"),
            .start_s = sqlite3_column_type(rows, 3) == SQLITE_NULL ? -1 : sqlite3_column_double(rows, 3),
            .end_s = sqlite3_column_type(rows, 4) == SQLITE_NULL ? -1 : sqlite3_column_double(rows, 4),
            .text = column_text(rows, 5), .language = column_text(rows, 6),
            .translation = column_text(rows, 7), .status = column_text(rows, 8),
            .refined = sqlite3_column_int(rows, 9) != 0
        };
        if (!visit(context, &row)) break;
    }
    if (rc == SQLITE_DONE || rc == SQLITE_ROW) result = 0;
done:
    sqlite3_finalize(rows);
    sqlite3_finalize(translated);
    sqlite3_finalize(refined);
    sqlite3_finalize(draft);
    sqlite3_finalize(kind);
    sqlite3_close(db);
    free(line);
    fclose(file);
    return result;
}

int ascolto_live_archive_read(const char *path, ascolto_live_archive_visit_t visit, void *context) {
    return ascolto_live_archive_read_until(path, visit, context, NULL, NULL);
}

static bool count_translation(void *context, const ascolto_live_archive_row_t *row) {
    int *counts = context;
    if (!strcmp(row->status, "ok") || (!*row->status && *row->translation)) counts[0]++;
    else if (!strcmp(row->status, "unavailable") || !strcmp(row->status, "not_installed") ||
             !strcmp(row->status, "unsupported")) counts[1]++;
    return true;
}

void ascolto_live_translation_summary(const char *path, int *ok, int *unavailable) {
    int counts[2] = {0, 0};
    ascolto_live_archive_read(path, count_translation, counts);
    if (ok) *ok = counts[0];
    if (unavailable) *unavailable = counts[1];
}
