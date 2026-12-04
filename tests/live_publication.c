/* Drive completed worker callbacks directly so the order of MIC, SYS, the
   translator, and disk failure is independent of model and system services. */
#include "../src/macos/live_runtime.c"
#include <assert.h>
#include <errno.h>

typedef struct {
    char directory[512], journal[1024], markdown[1024];
    ascolto_live_app_t *app;
    ascolto_live_runtime_t *runtime;
} fixture_t;

static fixture_t fixture(void) {
    fixture_t f = {.directory = "/tmp/ascolto-live-publication-XXXXXX"};
    assert(mkdtemp(f.directory));
    f.app = calloc(1, sizeof(*f.app));
    assert(f.app && !pthread_mutex_init(&f.app->live_lock, NULL));
    f.app->config.live_translation = true;
    snprintf(f.app->files.md_path, sizeof(f.app->files.md_path), "%s/transcript.md", f.directory);
    f.runtime = ascolto_live_runtime_start(f.app);
    assert(f.runtime);
    snprintf(f.journal, sizeof(f.journal), "%s", f.runtime->jsonl_path);
    snprintf(f.markdown, sizeof(f.markdown), "%s", f.runtime->md_path);
    return f;
}

static void cleanup(fixture_t *f) {
    char live_dir[600];
    snprintf(live_dir, sizeof(live_dir), "%s/Live-translation", f->directory);
    assert(!unlink(f->journal) && !unlink(f->markdown) && !rmdir(live_dir) && !rmdir(f->directory));
    pthread_mutex_destroy(&f->app->live_lock);
    free(f->app);
}

static void *publish_channel(void *context) {
    struct live_channel *channel = context;
    for (int i = 0; i < ASCOLTO_LIVE_TURNS_MAX; i++) {
        char text[64];
        snprintf(text, sizeof(text), "%s turn %d", channel->mic ? "MIC" : "SYS", i);
        caption_cb(channel, i + 20, i + 21, text, "Translated", "en", true);
    }
    return NULL;
}

static bool check_status(void *context, const ascolto_live_archive_row_t *row) {
    (void)context;
    if (!strcmp(row->text, "Missing language")) assert(!strcmp(row->status, "not_installed"));
    if (!strcmp(row->text, "Unsupported language")) assert(!strcmp(row->status, "unsupported"));
    if (!strcmp(row->text, "After disabling") || !strcmp(row->text, "After re-enabling"))
        assert(!strcmp(row->status, "not_requested") && !*row->translation);
    return true;
}

static void check_publication(void) {
    fixture_t f = fixture();
    struct live_channel *sys = f.runtime->sys_channel, *mic = f.runtime->mic_channel;
    caption_cb(sys, 10, 11, "Later start", "Later", "en", true);
    caption_cb(mic, 7, 14, "Earlier start", "Earlier", "en", true);
    ascolto_live_runtime_set_translation(f.runtime, false);
    caption_cb(sys, 12, 13, "After disabling", "Stale", "en", true);
    ascolto_live_runtime_set_translation(f.runtime, true);
    caption_cb(mic, 14, 15, "After re-enabling", "Stale", "en", true);
    for (int i = 2; i < 4; i++) {
        assert(!f.app->live_turns.turns[i].translated);
        assert(f.app->live_turns.turns[i].translation_state == ASCOLTO_LIVE_TRANSLATION_OFF);
    }
    mic->epoch = sys->epoch = f.runtime->translation_epoch;
    sys->translation_rc = ASCOLTO_TRANSLATION_NOT_INSTALLED;
    caption_cb(sys, 16, 17, "Missing language", "", "en", false);
    assert(f.app->live_language_missing);
    mic->translation_rc = ASCOLTO_TRANSLATION_UNSUPPORTED;
    caption_cb(mic, 18, 19, "Unsupported language", "", "en", false);
    pthread_t workers[2];
    assert(!pthread_create(&workers[0], NULL, publish_channel, mic));
    assert(!pthread_create(&workers[1], NULL, publish_channel, sys));
    for (int i = 0; i < 2; i++) assert(!pthread_join(workers[i], NULL));
    ascolto_live_runtime_stop(f.runtime);
    int ok, unavailable;
    ascolto_live_translation_summary(f.journal, &ok, &unavailable);
    assert(ok == 2 + 2 * ASCOLTO_LIVE_TURNS_MAX && unavailable == 2);
    assert(!ascolto_live_archive_read(f.journal, check_status, NULL));
    FILE *md = fopen(f.markdown, "r");
    assert(md);
    char *line = NULL;
    size_t size = 0;
    int previous = -1, blocks = 0;
    while (getline(&line, &size, md) >= 0) {
        int minute, second;
        if (sscanf(line, "## [%d:%d]", &minute, &second) == 2) {
            int time = minute * 60 + second;
            assert(time >= previous);
            previous = time;
            blocks++;
        }
        assert(!strstr(line, "Stale"));
    }
    assert(blocks == 6 + 2 * ASCOLTO_LIVE_TURNS_MAX);
    free(line);
    fclose(md);
    cleanup(&f);
}

static int refuse_write(void *context, const char *bytes, int length) {
    (void)bytes;
    (void)length;
    ascolto_live_app_t *app = context;
    assert(!pthread_mutex_trylock(&app->live_lock));
    assert(app->live_turns.count > 0);
    pthread_mutex_unlock(&app->live_lock);
    errno = ENOSPC;
    return -1;
}

static void check_disk_failure(void) {
    fixture_t f = fixture();
    fclose(f.runtime->md);
    f.runtime->md = funopen(f.app, NULL, refuse_write, NULL, NULL);
    assert(f.runtime->md);
    caption_cb(f.runtime->sys_channel, 0, 1, "Disk failure", "", "en", false);
    assert(f.app->live_turns.write_failed && f.app->live_turns.count == 1);
    fclose(f.runtime->md);
    fclose(f.runtime->jsonl);
    f.runtime->md = f.runtime->jsonl = NULL;
    /* A regular file prevents creating the directory for subsequent turns. */
    snprintf(f.runtime->directory, sizeof(f.runtime->directory), "%s/blocker", f.journal);
    caption_cb(f.runtime->mic_channel, 2, 3, "Still visible", "Visible", "en", true);
    assert(f.app->live_turns.count == 2 && f.app->live_turns.turns[1].translated);
    ascolto_live_runtime_stop(f.runtime);
    assert(f.app->live_turns.write_failed && strstr(f.app->live_status, "salvare"));
    cleanup(&f);
}

static int keep_draft(void *ctx, const float *pcm, int n, double start, const char *language,
                      const char *prompt, ascolto_stt_text_t *text, ascolto_stt_word_t *words,
                      int capacity, int *count) {
    (void)ctx; (void)pcm; (void)n; (void)language; (void)prompt;
    assert(capacity > 0);
    strcpy(text->text, "Identical");
    strcpy(words[0].text, text->text);
    words[0].start_s = start + 0.1;
    words[0].end_s = start + 0.2;
    *count = 1;
    return 0;
}

static int translate_draft(void *ctx, const char *text, const char *language, char *out,
                           size_t capacity, char *error, size_t error_cap) {
    (void)language; (void)error; (void)error_cap;
    ++*(int *)ctx;
    snprintf(out, capacity, "Translated %s", text);
    return 0;
}

static void check_fallback(void) {
    fixture_t f = fixture();
    ascolto_live_runtime_t *rt = f.runtime;
    /* Keep scheduling under the test's control; stop runs the normal drain. */
    rt->has_refiner = true;
    rt->refiner.refine = keep_draft;
    rt->ring[ASCOLTO_CHANNEL_SYS] = ascolto_live_ring_create(ASCOLTO_SAMPLE_RATE);
    assert(rt->ring[ASCOLTO_CHANNEL_SYS]);
    float pcm[ASCOLTO_SAMPLE_RATE] = {0};
    ascolto_live_ring_append(rt->ring[ASCOLTO_CHANNEL_SYS], pcm, ASCOLTO_SAMPLE_RATE, ASCOLTO_SAMPLE_RATE);
    int calls = 0;
    ascolto_live_runtime_set_translator_for_testing(rt, translate_draft, &calls);
    caption_cb(rt->sys_channel, 0, 1, "Identical", "", "en", false);
    refine_window(rt, ASCOLTO_CHANNEL_SYS, 0, 1);
    refine_window(rt, ASCOLTO_CHANNEL_SYS, 0, 1);
    assert(calls == 1 && f.app->live_turns.turns[0].translated);
    caption_cb(rt->mic_channel, 2, 3, "Outside ring", "", "en", false);
    refine_window(rt, ASCOLTO_CHANNEL_MIC, 2, 3);
    assert(calls == 2 && f.app->live_turns.turns[1].translated);
    for (int i = 0; i < ASCOLTO_LIVE_TURNS_MAX + 3; i++)
        caption_cb(rt->sys_channel, 4 + i, 5 + i, "Backlog", "", "en", false);
    ascolto_live_runtime_stop(rt);
    int ok, unavailable;
    ascolto_live_translation_summary(f.journal, &ok, &unavailable);
    assert(calls == ASCOLTO_LIVE_TURNS_MAX + 5 && ok == calls && unavailable == 0);
    cleanup(&f);
}

int main(void) {
    check_publication();
    check_disk_failure();
    check_fallback();
    puts("PASS concurrent publication, stale translation, chronology, snapshot lock, saving failures and draft fallback");
    return 0;
}
