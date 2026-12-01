/* Exercise the two callbacks that publish into one recording. Supplying the
 * completed turns here makes their overlap independent of model speed. */
#include "../src/macos/live_runtime.c"
#include <assert.h>
#include <sqlite3.h>

enum { turns_per_channel = 256 };

int ascolto_config_load_keywords(const ascolto_config_t *config, char *out, size_t capacity) {
    (void)config;
    assert(capacity);
    out[0] = 0;
    return 0;
}

int ascolto_whistle_transcribe(ascolto_whistle_t *engine, const float *pcm, int count,
                               const char *language, const char *keywords, bool timestamps,
                               ascolto_transcript_result_t *result) {
    (void)engine; (void)pcm; (void)count; (void)language; (void)keywords; (void)timestamps;
    strcpy(result->text, "fixture");
    strcpy(result->language, "en");
    return 0;
}

static void *publish_channel(void *context) {
    struct live_channel *channel = context;
    const char *name = channel->mic ? "MIC" : "SYS";
    for (int i = 0; i < turns_per_channel; i++) {
        char original[64], translated[64];
        snprintf(original, sizeof(original), "%s original %d", name, i);
        snprintf(translated, sizeof(translated), "%s translation %d", name, i);
        caption_cb(channel, i, i + 0.5, original, translated, "en", true);
    }
    return NULL;
}

static void verify_published_turns(const char *json_path, const char *md_path) {
    FILE *json = fopen(json_path, "r"), *md = fopen(md_path, "r");
    assert(json && md);
    sqlite3 *db = NULL;
    sqlite3_stmt *record = NULL;
    assert(sqlite3_open(":memory:", &db) == SQLITE_OK);
    assert(sqlite3_prepare_v2(db,
        "SELECT json_extract(?1,'$.channel'),json_extract(?1,'$.start_s'),"
        "json_extract(?1,'$.text'),json_extract(?1,'$.translation.text'),"
        "json_extract(?1,'$.translation.status')", -1, &record, NULL) == SQLITE_OK);

    bool seen[2][turns_per_channel] = {0};
    char *line = NULL;
    size_t capacity = 0;
    assert(getline(&line, &capacity, json) > 0 && strstr(line, "live_translation_start"));
    assert(getline(&line, &capacity, md) > 0 && getline(&line, &capacity, md) > 0);
    int count = 0;
    while (getline(&line, &capacity, json) > 0) {
        sqlite3_bind_text(record, 1, line, -1, SQLITE_TRANSIENT);
        assert(sqlite3_step(record) == SQLITE_ROW);
        const char *channel = (const char *)sqlite3_column_text(record, 0);
        assert(channel && (!strcmp(channel, "MIC") || !strcmp(channel, "SYS")));
        int mic = !strcmp(channel, "MIC"), index = sqlite3_column_int(record, 1);
        assert(index >= 0 && index < turns_per_channel && !seen[mic][index]);
        seen[mic][index] = true;
        char original[80], translated[80];
        snprintf(original, sizeof(original), "%s original %d", channel, index);
        snprintf(translated, sizeof(translated), "%s translation %d", channel, index);
        assert(!strcmp(original, (const char *)sqlite3_column_text(record, 2)));
        assert(!strcmp(translated, (const char *)sqlite3_column_text(record, 3)));
        assert(!strcmp("ok", (const char *)sqlite3_column_text(record, 4)));
        sqlite3_reset(record);

        assert(getline(&line, &capacity, md) > 0 && strstr(line, mic ? "Io" : "Altri"));
        assert(getline(&line, &capacity, md) == 1);
        assert(getline(&line, &capacity, md) > 0);
        line[strcspn(line, "\n")] = '\0';
        assert(!strcmp(line, original));
        assert(getline(&line, &capacity, md) == 1);
        assert(getline(&line, &capacity, md) > 0);
        line[strcspn(line, "\n")] = '\0';
        assert(!strcmp(line, translated));
        assert(getline(&line, &capacity, md) == 1);
        count++;
    }
    assert(count == 2 * turns_per_channel && fgetc(md) == EOF);
    free(line);
    sqlite3_finalize(record);
    sqlite3_close(db);
    fclose(md);
    fclose(json);
}

int main(void) {
    char dir[] = "/tmp/ascolto-caption-publication-XXXXXX";
    assert(mkdtemp(dir));
    ascolto_live_app_t *app = calloc(1, sizeof(*app));
    assert(app);
    assert(!pthread_mutex_init(&app->live_lock, NULL));
    assert(!pthread_mutex_init(&app->asr_lock, NULL));
    ascolto_whistle_t whistle = {.loaded = true};
    app->whistle = &whistle;
    app->config.live_translation = true;
    snprintf(app->files.md_path, sizeof(app->files.md_path), "%s/transcript.md", dir);
    ascolto_live_runtime_t *runtime = ascolto_live_runtime_start(app);
    assert(runtime);
    pthread_t mic, sys;
    assert(!pthread_create(&mic, NULL, publish_channel, &runtime->mic_channel));
    assert(!pthread_create(&sys, NULL, publish_channel, &runtime->sys_channel));
    assert(!pthread_join(mic, NULL) && !pthread_join(sys, NULL));
    verify_published_turns(runtime->jsonl_path, runtime->md_path);
    assert(runtime->turns == 2 * turns_per_channel && app->live_archive.end > 0);
    for (const char *turn = app->live_text; *turn;) {
        const char *end = strstr(turn, "\n\n");
        assert(*turn == '[' && end);
        const char *original = strchr(turn, '\n') + 1;
        const char *arrow = strstr(original, "\n→ ");
        assert(arrow && arrow < end);
        char channel[4], translated_channel[4];
        int i, j;
        assert(sscanf(original, "%3s original %d", channel, &i) == 2);
        assert(sscanf(arrow, "\n→ %3s translation %d", translated_channel, &j) == 2);
        assert(i == j && !strcmp(channel, translated_channel));
        turn = end + 2;
    }

    struct live_channel *channel = &runtime->mic_channel;
    char source[64], translated[64], language[16], error[64];
    ascolto_live_runtime_set_translation(runtime, false);
    assert(!transcribe_cb(channel, NULL, 0, source, sizeof(source), language, sizeof(language)));
    assert(translate_cb(channel, source, language, translated, sizeof(translated), error, sizeof(error)) != 0);
    caption_cb(channel, 300, 301, "Original only", "", "en", false);
    ascolto_live_runtime_set_translation(runtime, true);
    assert(!transcribe_cb(channel, NULL, 0, source, sizeof(source), language, sizeof(language)));
    caption_cb(channel, 302, 303, "Pack unavailable", "", "en", false);
    assert(!transcribe_cb(channel, NULL, 0, source, sizeof(source), language, sizeof(language)));
    ascolto_live_runtime_set_translation(runtime, false);
    ascolto_live_runtime_set_translation(runtime, true);
    caption_cb(channel, 304, 305, "Old request", "Stale translation", "en", true);
    assert(!strstr(app->live_text, "Stale translation"));
    int ok = 0, unavailable = 0;
    ascolto_live_translation_summary(runtime->jsonl_path, &ok, &unavailable);
    assert(ok == 2 * turns_per_channel && unavailable == 1);
    /* A failed second artifact must leave the JSON count unchanged. The panel
       continues to show the original and keeps the error across toggles. */
    assert(freopen(runtime->md_path, "r", runtime->md));
    int saved = runtime->turns;
    caption_cb(channel, 306, 307, "Visible despite disk failure", "", "en", false);
    assert(runtime->turns == saved && app->live_archive.write_failed);
    assert(strstr(app->live_text, "Visible despite disk failure"));
    ascolto_live_runtime_set_translation(runtime, false);
    char failure[sizeof(app->live_status)];
    snprintf(failure, sizeof(failure), "%s", app->live_status);
    assert(!strcmp(failure, "Impossibile salvare la traduzione live"));
    ascolto_live_translation_summary(runtime->jsonl_path, &ok, &unavailable);
    assert(ok == 2 * turns_per_channel && unavailable == 1);
    char json_path[1024], md_path[1024], live_dir[512];
    snprintf(json_path, sizeof(json_path), "%s", runtime->jsonl_path);
    snprintf(md_path, sizeof(md_path), "%s", runtime->md_path);
    snprintf(live_dir, sizeof(live_dir), "%s", runtime->directory);
    ascolto_live_runtime_stop(runtime);
    assert(!strcmp(failure, app->live_status));
    assert(!unlink(json_path) && !unlink(md_path) && !rmdir(live_dir) && !rmdir(dir));
    pthread_mutex_destroy(&app->live_lock);
    pthread_mutex_destroy(&app->asr_lock);
    free(app);
    puts("Concurrent MIC/SYS artifacts, panel turns, disabled and stale translation checks passed");
    return 0;
}
