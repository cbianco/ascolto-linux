#include "ascolto.h"
#include "ascolto/filesystem.h"
#include "ascolto/offline.h"
#include "live_refiner.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int failures;

static void check(int condition, const char *message) {
    printf("[%s] %s\n", condition ? "PASS" : "FAIL", message);
    if (!condition) failures++;
}

static char *read_file(const char *path) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    fseek(file, 0, SEEK_SET);
    if (size < 0) { fclose(file); return NULL; }
    char *data = calloc((size_t)size + 1, 1);
    if (data) fread(data, 1, (size_t)size, file);
    fclose(file);
    return data;
}

static void verify_keyword_merge(void) {
    char buffer[64];
    snprintf(buffer, sizeof(buffer), "PipeWire");
    ascolto_keywords_append_attendees(buffer, sizeof(buffer), "");
    check(!strcmp(buffer, "PipeWire"), "empty attendees keep the keywords");
    ascolto_keywords_append_attendees(buffer, sizeof(buffer), NULL);
    check(!strcmp(buffer, "PipeWire"), "missing attendees keep the keywords");
    buffer[0] = 0;
    ascolto_keywords_append_attendees(buffer, sizeof(buffer), "Giulia Bianchi,Acme Robotics");
    check(!strcmp(buffer, "Giulia Bianchi\nAcme Robotics"), "attendees alone start a line list");
    snprintf(buffer, sizeof(buffer), "PipeWire");
    ascolto_keywords_append_attendees(buffer, sizeof(buffer), "Giulia Bianchi,Acme Robotics");
    check(!strcmp(buffer, "PipeWire\nGiulia Bianchi\nAcme Robotics"), "attendees follow the keywords");
    char tiny[12];
    snprintf(tiny, sizeof(tiny), "PipeWire");
    ascolto_keywords_append_attendees(tiny, sizeof(tiny), "Giulia Bianchi,Acme Robotics");
    check(!strcmp(tiny, "PipeWire\nGi"), "a tiny buffer truncates without overflowing");
}

/* --------------------------------------------------------------------------
 * Sliding-window refinement, driven through the live runtime with a fake model.
 * -------------------------------------------------------------------------- */

typedef struct {
    int calls;
    int delay_us;
    int stall_first_us;
    bool fail;
    double last_start_s;
    int last_count;
} fake_refiner_t;

/* One word every 0.5 s of the window, timed on the runtime timeline, so a
 * refined turn's text says which window produced it. */
static int fake_refine(void *context, const float *pcm, int count, double window_start_s,
                       const char *language, const char *prompt,
                       ascolto_stt_text_t *out, ascolto_stt_word_t *words, int words_cap,
                       int *word_count) {
    fake_refiner_t *fake = context;
    (void)pcm;
    (void)language;
    (void)prompt;
    fake->calls++;
    fake->last_start_s = window_start_s;
    fake->last_count = count;
    int delay_us = fake->delay_us;
    if (fake->calls == 1 && fake->stall_first_us > delay_us) delay_us = fake->stall_first_us;
    if (delay_us > 0) usleep((useconds_t)delay_us);
    if (fake->fail) return -1;
    int written = 0;
    size_t used = 0;
    double length = (double)count / ASCOLTO_SAMPLE_RATE;
    /* Align words on the absolute timeline, so the same turn gets the same
       text in overlapping windows and a second window changes nothing. */
    double first = ceil(window_start_s * 2.0 - 1e-9) / 2.0;
    for (double at = first - window_start_s; at < length && written < words_cap; at += 0.5) {
        ascolto_stt_word_t *word = &words[written];
        memset(word, 0, sizeof(*word));
        word->start_s = (float)at;
        word->end_s = (float)(at + 0.3);
        unsigned long ms = (unsigned long)((window_start_s + at) * 1000.0 + 0.5);
        snprintf(word->text, sizeof(word->text), " R%lu", ms);
        size_t add = strlen(word->text);
        if (used + add < sizeof(out->text)) {
            memcpy(out->text + used, word->text, add + 1);
            used += add;
        }
        written++;
    }
    snprintf(out->language, sizeof(out->language), "en");
    *word_count = written;
    return 0;
}

typedef struct {
    int calls;
    char sources[64][ASCOLTO_LIVE_TURN_TEXT_MAX];
} fake_translator_t;

static int fake_translate(void *context, const char *text, const char *source_language,
                          char *translated, size_t translated_cap,
                          char *error, size_t error_cap) {
    fake_translator_t *fake = context;
    (void)source_language;
    (void)error;
    (void)error_cap;
    if (fake && fake->calls < 64)
        snprintf(fake->sources[fake->calls], sizeof(fake->sources[0]), "%s", text ? text : "");
    if (fake) fake->calls++;
    snprintf(translated, translated_cap, "IT:%s", text ? text : "");
    return 0;
}

typedef struct {
    char directory[64];
    char jsonl_path[1024];
    char md_path[1024];
    ascolto_config_t config;
    ascolto_live_app_t app;
    ascolto_live_runtime_t *runtime;
} refine_session_t;

static bool refine_session_open_translate(refine_session_t *session, ascolto_whistle_t *whistle,
                                          const ascolto_live_refiner_t *refiner, bool translate) {
    char directory[] = "/tmp/ascolto-live-refine-XXXXXX";
    if (!mkdtemp(directory)) return false;
    snprintf(session->directory, sizeof(session->directory), "%s", directory);
    ascolto_mkdir_p(session->directory);
    ascolto_config_init_defaults(&session->config);
    snprintf(session->config.config_path, sizeof(session->config.config_path), "%s/config.json",
             session->directory);
    snprintf(session->config.output_dir, sizeof(session->config.output_dir), "%s",
             session->directory);
    snprintf(session->config.language, sizeof(session->config.language), "en");
    session->config.live_translation = translate;
    if (ascolto_config_save(&session->config, NULL) != 0) return false;
    ascolto_db_t *database = NULL;
    if (ascolto_storage_open(session->config.config_path, &database) != 0) return false;
    if (database) {
        ascolto_storage_set_keywords(database, "PipeWire");
        ascolto_db_close(database);
    }
    memset(&session->app, 0, sizeof(session->app));
    pthread_mutex_init(&session->app.asr_lock, NULL);
    pthread_mutex_init(&session->app.live_lock, NULL);
    session->app.whistle = whistle;
    session->app.config = session->config;
    snprintf(session->app.call_meta.calendar_attendees,
             sizeof(session->app.call_meta.calendar_attendees), "%s",
             "Giulia Bianchi,Acme Robotics");
    snprintf(session->app.files.md_path, sizeof(session->app.files.md_path), "%s/transcript.md",
             session->directory);
    session->runtime = ascolto_live_runtime_start_with_refiner(&session->app, refiner);
    snprintf(session->jsonl_path, sizeof(session->jsonl_path),
             "%s/Live-translation/live-translation.jsonl", session->directory);
    snprintf(session->md_path, sizeof(session->md_path),
             "%s/Live-translation/live-translation.md", session->directory);
    return session->runtime != NULL;
}

static bool refine_session_open(refine_session_t *session, ascolto_whistle_t *whistle,
                                const ascolto_live_refiner_t *refiner) {
    return refine_session_open_translate(session, whistle, refiner, false);
}

/* Speech on SYS; the microphone gets either the same speech or silence, so a
 * silent channel can be shown to cost no refinement work. Paced so the live
 * workers keep up: the fixture is replayed faster than real time but never fast
 * enough to make the live queue drop audio, which would make the counts depend
 * on machine load. */
static void refine_session_feed(refine_session_t *session, const ascolto_audio_buffer_t *audio,
                                int repeats, bool mic_speech) {
    static float silence[ASCOLTO_SAMPLE_RATE];
    memset(silence, 0, sizeof(silence));
    for (int repeat = 0; repeat < repeats; repeat++) {
        for (int position = 0; position < audio->num_samples; position += 320) {
            int count = audio->num_samples - position;
            if (count > 320) count = 320;
            const float *mic = mic_speech ? audio->samples + position : silence;
            ascolto_live_runtime_feed(session->runtime, ASCOLTO_CHANNEL_SYS, audio->samples + position,
                                      count);
            ascolto_live_runtime_feed(session->runtime, ASCOLTO_CHANNEL_MIC, mic, count);
            usleep(3300);
        }
        for (int position = 0; position < ASCOLTO_SAMPLE_RATE; position += 320) {
            int count = ASCOLTO_SAMPLE_RATE - position;
            if (count > 320) count = 320;
            ascolto_live_runtime_feed(session->runtime, ASCOLTO_CHANNEL_SYS, silence + position, count);
            ascolto_live_runtime_feed(session->runtime, ASCOLTO_CHANNEL_MIC, silence + position, count);
            usleep(3300);
        }
    }
}

/* Leaves speech in the live queue so the worker flush, and therefore the last
 * draft, happens during stop instead of before it. */
static void refine_session_feed_burst(refine_session_t *session,
                                      const ascolto_audio_buffer_t *audio, int samples) {
    float silence[320] = {0};
    if (samples > audio->num_samples) samples = audio->num_samples;
    for (int position = 0; position < samples; position += 320) {
        int count = samples - position;
        if (count > 320) count = 320;
        ascolto_live_runtime_feed(session->runtime, ASCOLTO_CHANNEL_SYS,
                                  audio->samples + position, count);
        ascolto_live_runtime_feed(session->runtime, ASCOLTO_CHANNEL_MIC, silence, count);
    }
}

/* Returns how long the stop took, for the stop-drain bound. */
static double refine_session_close(refine_session_t *session, ascolto_live_turns_t *turns,
                                   char **jsonl, char **md) {
    struct timespec started, ended;
    clock_gettime(CLOCK_MONOTONIC, &started);
    ascolto_live_runtime_stop(session->runtime);
    session->runtime = NULL;
    clock_gettime(CLOCK_MONOTONIC, &ended);
    double elapsed = (double)(ended.tv_sec - started.tv_sec) +
                     (double)(ended.tv_nsec - started.tv_nsec) / 1e9;
    ascolto_live_app_copy_live_state(&session->app, turns, NULL, 0, NULL, NULL);
    if (jsonl) *jsonl = read_file(session->jsonl_path);
    if (md) *md = read_file(session->md_path);
    pthread_mutex_destroy(&session->app.asr_lock);
    pthread_mutex_destroy(&session->app.live_lock);
    return elapsed;
}

static bool turns_all_settled(const ascolto_live_turns_t *turns) {
    for (int index = 0; turns && index < turns->count; index++)
        if (!turns->turns[index].settled) return false;
    return true;
}

static bool next_line(const char *text, size_t *offset, char *line, size_t cap) {
    size_t length = strlen(text);
    if (*offset >= length) return false;
    size_t start = *offset;
    size_t end = start;
    while (end < length && text[end] != '\n') end++;
    size_t count = end - start;
    if (count > cap - 1) count = cap - 1;
    memcpy(line, text + start, count);
    line[count] = '\0';
    *offset = end + 1;
    return true;
}

static int count_lines_with(const char *text, const char *needle) {
    char line[8192];
    size_t offset = 0;
    int count = 0;
    while (text && next_line(text, &offset, line, sizeof(line)))
        if (strstr(line, needle)) count++;
    return count;
}

/* Every line is one complete JSON object: append-only, never interleaved. */
static bool jsonl_lines_well_formed(const char *text) {
    char line[8192];
    size_t offset = 0;
    bool ok = true;
    while (text && next_line(text, &offset, line, sizeof(line))) {
        size_t length = strlen(line);
        if (length == 0) continue;
        ok = ok && line[0] == '{' && line[length - 1] == '}';
    }
    return ok;
}

/* The Markdown keeps one block per final turn, in the same timeline order as
 * the copied store: exactly the derived view the ticket describes. */
static int markdown_sources(const char *md, char out[][ASCOLTO_LIVE_TURN_TEXT_MAX], int cap) {
    char line[8192];
    size_t offset = 0;
    int count = 0;
    bool expect_source = false;
    while (md && next_line(md, &offset, line, sizeof(line))) {
        if (!line[0]) continue;
        if (!strncmp(line, "## [", 4)) {
            expect_source = true;
            continue;
        }
        if (!expect_source) continue;
        if (count < cap)
            snprintf(out[count], ASCOLTO_LIVE_TURN_TEXT_MAX, "%s", line);
        count++;
        expect_source = false;
    }
    return count;
}

static void sorted_turn_order(const ascolto_live_turns_t *turns, int *order) {
    for (int index = 0; turns && index < turns->count; index++) {
        order[index] = index;
        int position = index;
        while (position > 0 &&
               turns->turns[order[position - 1]].start_s >
                   turns->turns[order[position]].start_s) {
            int swap = order[position - 1];
            order[position - 1] = order[position];
            order[position] = swap;
            position--;
        }
    }
}

static void check_markdown_turns(const char *md, const ascolto_live_turns_t *turns,
                                 const char *label) {
    char sources[ASCOLTO_LIVE_TURNS_MAX][ASCOLTO_LIVE_TURN_TEXT_MAX];
    int count = markdown_sources(md, sources, ASCOLTO_LIVE_TURNS_MAX);
    char message[160];
    snprintf(message, sizeof(message), "%s Markdown has one block per final turn", label);
    int expected = turns ? turns->count : 0;
    check(count == expected, message);
    if (count != expected) return;
    int order[ASCOLTO_LIVE_TURNS_MAX];
    sorted_turn_order(turns, order);
    bool matches = true;
    for (int index = 0; index < count; index++)
        if (strcmp(sources[index], turns->turns[order[index]].text) != 0) matches = false;
    snprintf(message, sizeof(message),
             "%s Markdown uses final text once, in timeline order", label);
    check(matches, message);
}

/* Drafts precede corrections (by turn id), corrections never name a turn the
 * watermark had already retired, and a JSON-channel with no speech has none. */
static void check_refined_events(const char *jsonl, const ascolto_live_turns_t *turns) {
    enum { ORDINALS = 64 };
    long draft_line[ORDINALS][2];
    for (int turn = 0; turn < ORDINALS; turn++) {
        draft_line[turn][0] = -1;
        draft_line[turn][1] = -1;
    }
    char line[8192];
    size_t offset = 0;
    long index = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (strstr(line, "\"event\":\"live_translation\"")) {
            int channel = strstr(line, "\"channel\":\"MIC\"") ? 0 : 1;
            const char *turn = strstr(line, "\"turn\":");
            if (turn) {
                long value = strtol(turn + 7, NULL, 10);
                if (value > 0 && value < ORDINALS) draft_line[value][channel] = index;
            }
        }
        index++;
    }

    bool drafts_first = true, final_stable = true, listed_something = false;
    int refined_ok = 0;
    offset = 0;
    index = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (!strstr(line, "\"event\":\"refined\"")) { index++; continue; }
        int channel = strstr(line, "\"channel\":\"MIC\"") ? 0 : 1;
        double window_start_s = 0;
        const char *start = strstr(line, "\"window_start_s\":");
        if (start) window_start_s = strtod(start + 17, NULL);
        if (strstr(line, "\"status\":\"ok\"")) refined_ok++;
        const char *cursor = strstr(line, "\"turns\":[");
        if (!cursor) { index++; continue; }
        cursor += 9;
        while ((cursor = strstr(cursor, "{\"turn\":")) != NULL) {
            long ordinal = strtol(cursor + 8, NULL, 10);
            cursor += 8;
            listed_something = true;
            bool drafted = ordinal > 0 && ordinal < ORDINALS &&
                           draft_line[ordinal][channel] >= 0 && draft_line[ordinal][channel] < index;
            drafts_first = drafts_first && drafted;
            for (int position = 0; turns && position < turns->count; position++) {
                const ascolto_live_turn_t *turn = &turns->turns[position];
                int turn_channel = turn->channel == ASCOLTO_CHANNEL_MIC ? 0 : 1;
                if (turn_channel != channel || turn->ordinal != (uint32_t)ordinal) continue;
                if (window_start_s > turn->start_s) final_stable = false;
            }
        }
        index++;
    }
    check(refined_ok > 0, "at least one refinement is applied to turns");
    check(listed_something, "a refined event lists the turns it replaced");
    check(drafts_first, "every corrected turn has an earlier draft event");
    check(final_stable, "a final turn is never named by a later window");
}

typedef struct {
    int channel;
    uint32_t turn;
    char source[ASCOLTO_LIVE_TURN_TEXT_MAX];
    bool ok;
} translated_event_t;

static int collect_translated_events(const char *jsonl, translated_event_t *out, int cap) {
    char line[8192];
    size_t offset = 0;
    int count = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (!strstr(line, "\"event\":\"translated\"")) continue;
        translated_event_t event = {0};
        event.channel = strstr(line, "\"channel\":\"MIC\"") ? 0 : 1;
        const char *turn = strstr(line, "\"turn\":");
        if (!turn) continue;
        event.turn = (uint32_t)strtoul(turn + strlen("\"turn\":"), NULL, 10);
        const char *source = strstr(line, "\"source\":");
        if (source) {
            source += strlen("\"source\":");
            while (*source == ' ') source++;
            if (*source == '"') source++;
            size_t used = 0;
            while (*source && *source != '"' && used + 1 < sizeof(event.source)) {
                if (*source == '\\' && source[1]) source++;
                event.source[used++] = *source++;
            }
            event.source[used] = '\0';
        }
        event.ok = strstr(line, "\"status\":\"ok\"") != NULL;
        if (out && count < cap) out[count] = event;
        count++;
    }
    return count;
}

static int count_channel_events(const char *jsonl, const char *event, const char *channel) {
    char line[8192];
    size_t offset = 0;
    int count = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line)))
        if (strstr(line, event) && strstr(line, channel)) count++;
    return count;
}

static int collect_channel_windows(const char *jsonl, const char *channel,
                                   ascolto_live_window_t *out, int cap) {
    char line[8192];
    size_t offset = 0;
    int count = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (!strstr(line, "\"event\":\"refined\"") || !strstr(line, channel)) continue;
        const char *start = strstr(line, "\"window_start_s\":");
        const char *end = strstr(line, "\"window_end_s\":");
        if (!start || !end) continue;
        if (out && count < cap) {
            out[count].start_s = strtod(start + strlen("\"window_start_s\":"), NULL);
            out[count].end_s = strtod(end + strlen("\"window_end_s\":"), NULL);
        }
        count++;
    }
    return count;
}

/* Coverage and backlog order come from the append-only JSONL itself: every
 * draft is inside some window, and catch-up windows are contiguous. */
static void check_slow_backlog(const char *jsonl, const ascolto_live_turns_t *turns) {
    enum { WINDOWS = 128 };
    ascolto_live_window_t windows[WINDOWS];
    const char *sys = "\"channel\":\"SYS\"";
    int window_count = collect_channel_windows(jsonl, sys, windows, WINDOWS);
    int sys_turns = 0, uncovered = 0;
    for (int position = 0; turns && position < turns->count; position++) {
        const ascolto_live_turn_t *turn = &turns->turns[position];
        if (turn->channel != ASCOLTO_CHANNEL_SYS) continue;
        sys_turns++;
        bool covered = false;
        for (int index = 0; index < window_count && index < WINDOWS; index++)
            if (windows[index].start_s <= turn->start_s + 0.001 &&
                turn->end_s <= windows[index].end_s + 0.001)
                covered = true;
        if (!covered) uncovered++;
    }
    check(sys_turns > 0 && uncovered == 0, "every SYS turn is covered by a refinement window");

    char line[8192];
    size_t offset = 0;
    double newest_end = 0, previous_catchup_end = -1;
    bool have_catchup = false, contiguous = true, bounded = true;
    int catchups = 0, refined_seen = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (strstr(line, "\"event\":\"live_translation\"") && strstr(line, sys)) {
            const char *end = strstr(line, "\"end_s\":");
            if (!end) continue;
            double value = strtod(end + strlen("\"end_s\":"), NULL);
            if (value > newest_end) newest_end = value;
        } else if (strstr(line, "\"event\":\"refined\"") && strstr(line, sys)) {
            const char *start = strstr(line, "\"window_start_s\":");
            const char *end = strstr(line, "\"window_end_s\":");
            if (!start || !end) continue;
            double window_start = strtod(start + strlen("\"window_start_s\":"), NULL);
            double window_end = strtod(end + strlen("\"window_end_s\":"), NULL);
            /* The first window has no older backlog to catch up: drafts that
               arrive during its decode can make it look like one. */
            bool first = refined_seen == 0;
            refined_seen++;
            bool catchup = !first && newest_end > 0 &&
                           window_end < newest_end - 0.001;
            if (catchup) {
                if (have_catchup && window_start > previous_catchup_end + 0.01)
                    contiguous = false;
                previous_catchup_end = window_end;
                have_catchup = true;
                catchups++;
            } else if (!first && newest_end > 0 &&
                       window_end < newest_end - (ASCOLTO_LIVE_REFINE_WINDOW_S + 5.0)) {
                bounded = false;
            }
        }
    }
    check(contiguous, "catch-up windows are contiguous");
    check(bounded, "a normal window stays within one window of the newest draft");
    check(catchups > 0, "a slow refiner exercises catch-up windows");
}

static void check_stop_drain_events(const char *jsonl) {
    int last_draft[2] = {-1, -1};
    int line_index = 0;
    char line[8192];
    size_t offset = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        int channel = strstr(line, "\"channel\":\"MIC\"") ? 0 : 1;
        if (strstr(line, "\"event\":\"live_translation\"")) last_draft[channel] = line_index;
        line_index++;
    }
    int after[2] = {0, 0};
    offset = 0;
    line_index = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (strstr(line, "\"event\":\"refined\"")) {
            int channel = strstr(line, "\"channel\":\"MIC\"") ? 0 : 1;
            if (last_draft[channel] >= 0 && line_index > last_draft[channel]) after[channel]++;
        }
        line_index++;
    }
    /* The last draft is flushed by the stop: after it only the window already
       in flight and one drain window per channel may complete. */
    check(after[0] <= 2 && after[1] <= 2,
          "stop drains at most one window per channel after its last draft");
}

static void test_refinement_with_fake(ascolto_whistle_t *whistle,
                                      const ascolto_audio_buffer_t *audio) {
    /* Enough repeats with a quiet second between them to pass 30 s, so turns
       leave the window and become final. */
    const int repeats = 10;

    fake_refiner_t fast = {0};
    ascolto_live_refiner_t refiner = { fake_refine, &fast, "fake-refiner" };
    refine_session_t session;
    ascolto_live_turns_t refined_turns = {0};
    char *jsonl = NULL, *md = NULL;
    if (!refine_session_open(&session, whistle, &refiner)) {
        check(0, "refinement runtime starts");
        return;
    }
    check(strstr(ascolto_live_runtime_keywords(session.runtime), "PipeWire") != NULL &&
              strstr(ascolto_live_runtime_keywords(session.runtime), "Acme Robotics") != NULL,
          "the refiner prompt carries keywords and attendees");
    refine_session_feed(&session, audio, repeats - 2, false);
    usleep(1000 * 1000);
    char *mid_markdown = read_file(session.md_path);
    refine_session_feed(&session, audio, 2, false);
    refine_session_close(&session, &refined_turns, &jsonl, &md);

    check(jsonl != NULL && md != NULL, "refinement artifacts exist");
    check(mid_markdown != NULL && strstr(mid_markdown, "## [") != NULL,
          "the Markdown snapshot mid-run contains final turns");
    check(mid_markdown && md && !strncmp(md, mid_markdown, strlen(mid_markdown)),
          "the Markdown is append-only during capture");
    check_markdown_turns(md, &refined_turns, "refined");
    free(mid_markdown);
    if (!jsonl) return;
    check(fast.calls >= 1, "the refiner is called for a speaking channel");
    check(fast.last_count > 0 && fast.last_count <= ASCOLTO_SAMPLE_RATE * 31,
          "the refined window is a bounded span of audio");
    check(strstr(jsonl, "\"provisional\":true") != NULL, "draft events keep their schema");
    check(strstr(jsonl, "\"turn\":") != NULL, "draft events carry their turn id");
    check(strstr(jsonl, "\"event\":\"live_translation\"") != NULL, "JSONL contains drafts");
    check(strstr(jsonl, "\"event\":\"refined\"") != NULL, "JSONL contains refinements");
    check(strstr(jsonl, "\"event\":\"refined\",\"channel\":\"MIC\"") == NULL,
          "a silent channel produces no refinement call");
    check(strstr(jsonl, "\"model\":\"fake-refiner\"") != NULL, "a refined event names its model");
    check(jsonl_lines_well_formed(jsonl), "every JSONL line is one complete object");
    check_refined_events(jsonl, &refined_turns);

    int refined_sys = 0;
    bool replaced_text = true, mic_drafts = true;
    for (int position = 0; position < refined_turns.count; position++) {
        const ascolto_live_turn_t *turn = &refined_turns.turns[position];
        if (turn->channel != ASCOLTO_CHANNEL_SYS) {
            mic_drafts = mic_drafts && turn->state == ASCOLTO_LIVE_TURN_DRAFT;
            continue;
        }
        if (turn->state != ASCOLTO_LIVE_TURN_REFINED) continue;
        refined_sys++;
        bool shaped = turn->text[0] == 'R' && turn->text[1] >= '0' && turn->text[1] <= '9';
        replaced_text = replaced_text && shaped;
    }
    check(refined_sys > 0, "the system channel's turns become refined");
    check(replaced_text, "a refined turn shows the replacement, not the draft");
    check(mic_drafts, "a silent microphone keeps its drafts");
    check(turns_all_settled(&refined_turns), "every turn is settled after stop");
    check(md != NULL && strstr(md, "# Live translation"), "Markdown is still written");
    free(jsonl);
    free(md);
    jsonl = md = NULL;

    /* A failing model never removes text: the drafts stay exactly as captioned. */
    fake_refiner_t failing = {0};
    failing.fail = true;
    ascolto_live_refiner_t failing_refiner = { fake_refine, &failing, "fake-refiner" };
    ascolto_live_turns_t failed_turns = {0};
    if (!refine_session_open(&session, whistle, &failing_refiner)) {
        check(0, "failing-runtime starts");
        return;
    }
    refine_session_feed(&session, audio, repeats, false);
    refine_session_close(&session, &failed_turns, &jsonl, &md);

    check(failing.calls >= 1, "the failing refiner is still called");
    if (!jsonl) return;
    int sys_turns = 0;
    bool all_draft = true, text_kept = true;
    for (int position = 0; position < failed_turns.count; position++) {
        const ascolto_live_turn_t *turn = &failed_turns.turns[position];
        if (turn->channel != ASCOLTO_CHANNEL_SYS) continue;
        sys_turns++;
        all_draft = all_draft && turn->state == ASCOLTO_LIVE_TURN_DRAFT;
        text_kept = text_kept && turn->text[0] != '\0';
    }
    check(sys_turns > 0 && all_draft, "a failed refinement leaves every draft visible");
    check(text_kept, "a failed refinement never removes text");
    check(turns_all_settled(&failed_turns), "settled turns outlive a failed refinement");
    check(strstr(jsonl, "\"status\":\"failed\"") != NULL, "a failed refinement is recorded");
    check(strstr(jsonl, "\"turns\":[]") != NULL, "a failed refinement replaces no turn");
    check(jsonl_lines_well_formed(jsonl), "failed refinements keep the JSONL well formed");
    free(jsonl);
    free(md);
    jsonl = md = NULL;

    /* A slow model must not cost a single caption: feed never waits on it. The
       comparison does not need to cross the window, only to keep the same audio
       in both runs. */
    const int compare_repeats = 6;
    fake_refiner_t delayed = {0};
    delayed.delay_us = 300 * 1000;
    ascolto_live_refiner_t delayed_refiner = { fake_refine, &delayed, "fake-refiner" };
    ascolto_live_turns_t delayed_turns = {0};
    if (!refine_session_open(&session, whistle, &delayed_refiner)) {
        check(0, "delayed-runtime starts");
        return;
    }
    refine_session_feed(&session, audio, compare_repeats, false);
    refine_session_close(&session, &delayed_turns, &jsonl, &md);
    check(delayed.calls >= 1, "the slow refiner still runs");
    int delayed_drafts = count_lines_with(jsonl, "\"event\":\"live_translation\"");
    free(jsonl);
    free(md);
    jsonl = md = NULL;

    ascolto_live_turns_t baseline_turns = {0};
    if (!refine_session_open(&session, whistle, NULL)) {
        check(0, "baseline runtime starts");
        return;
    }
    refine_session_feed(&session, audio, compare_repeats, false);
    refine_session_close(&session, &baseline_turns, &jsonl, &md);
    int baseline_drafts = count_lines_with(jsonl, "\"event\":\"live_translation\"");
    check(strstr(jsonl, "\"event\":\"refined\"") == NULL,
          "without a refiner the JSONL has no correction");
    free(jsonl);
    free(md);
    check(baseline_drafts > 0, "the baseline still captions");
    check(turns_all_settled(&baseline_turns), "without a refiner every turn is settled");
    check(delayed_drafts == baseline_drafts,
          "a slow refinement never costs a caption");
}

/* A slow refiner on more than a minute of speech: captions coalesce, catch-up
 * covers every backlog turn, and the drain does not delay stop. */
static void test_coalescing_queue(ascolto_whistle_t *whistle,
                                  const ascolto_audio_buffer_t *audio) {
    fake_refiner_t slow = {0};
    slow.delay_us = 1500 * 1000;
    /* Hold the first window long enough to build a real backlog. */
    slow.stall_first_us = 10 * 1000 * 1000;
    ascolto_live_refiner_t refiner = { fake_refine, &slow, "slow-refiner" };
    refine_session_t session;
    ascolto_live_turns_t turns = {0};
    char *jsonl = NULL, *md = NULL;
    if (!refine_session_open(&session, whistle, &refiner)) {
        check(0, "coalescing runtime starts");
        return;
    }
    const int repeats = 15; /* english_sample plus a quiet second per repeat */
    refine_session_feed(&session, audio, repeats, false);
    /* No new captions now: let the catch-up finish before stop. */
    usleep(6 * 1000 * 1000);
    refine_session_close(&session, &turns, &jsonl, &md);

    check(jsonl != NULL, "coalescing run writes its JSONL");
    if (!jsonl) return;
    int drafts = count_channel_events(jsonl, "\"event\":\"live_translation\"",
                                      "\"channel\":\"SYS\"");
    check(drafts > 0, "the long run produces SYS drafts");
    check(slow.calls < drafts, "a slow refiner coalesces several pauses into one window");
    check_slow_backlog(jsonl, &turns);
    free(jsonl);
    free(md);
}

/* Stop with refinement still behind: at most one window per channel runs after
 * its last draft and the join is bounded by the model delay. */
static void test_stop_drain(ascolto_whistle_t *whistle,
                            const ascolto_audio_buffer_t *audio) {
    fake_refiner_t slow = {0};
    slow.delay_us = 1500 * 1000;
    ascolto_live_refiner_t refiner = { fake_refine, &slow, "slow-refiner" };
    refine_session_t session;
    ascolto_live_turns_t turns = {0};
    char *jsonl = NULL, *md = NULL;
    if (!refine_session_open(&session, whistle, &refiner)) {
        check(0, "stop-drain runtime starts");
        return;
    }
    refine_session_feed(&session, audio, 6, false);
    /* Queue the last speech without waiting: its draft arrives during stop. */
    refine_session_feed_burst(&session, audio, (int)(1.9 * ASCOLTO_SAMPLE_RATE));
    double stop_s = refine_session_close(&session, &turns, &jsonl, &md);

    check(stop_s <= 1.5 * 3.0 + 2.0, "stop joins the refinement within the bounded drain");
    /* The last phrase is flushed by the stop itself, while a window is still in
       flight: the drain must still correct it. */
    const ascolto_live_turn_t *last_sys = NULL;
    for (int index = 0; index < turns.count; index++)
        if (turns.turns[index].channel == ASCOLTO_CHANNEL_SYS &&
            (!last_sys || turns.turns[index].ordinal > last_sys->ordinal))
            last_sys = &turns.turns[index];
    check(last_sys && last_sys->state == ASCOLTO_LIVE_TURN_REFINED,
          "the last phrase before stop is corrected by the drain");
    check(jsonl != NULL, "stop-drain run writes its JSONL");
    if (jsonl) check_stop_drain_events(jsonl);
    free(jsonl);
    free(md);
}

/* With correction active, only refined text is translated; identical text in a
 * later window is not translated again. */
static void test_refined_translation(ascolto_whistle_t *whistle,
                                     const ascolto_audio_buffer_t *audio) {
    fake_refiner_t fast = {0};
    ascolto_live_refiner_t refiner = { fake_refine, &fast, "fake-refiner" };
    fake_translator_t translator = {0};
    refine_session_t session;
    ascolto_live_turns_t turns = {0};
    char *jsonl = NULL, *md = NULL;
    if (!refine_session_open_translate(&session, whistle, &refiner, true)) {
        check(0, "translated refinement runtime starts");
        return;
    }
    ascolto_live_runtime_set_translator_for_testing(session.runtime, fake_translate, &translator);
    refine_session_feed(&session, audio, 10, false);
    refine_session_close(&session, &turns, &jsonl, &md);

    check(jsonl != NULL, "translated refinement writes its JSONL");
    if (!jsonl) return;
    check(translator.calls > 0, "refined turns reach the translator");
    check(strstr(jsonl, "\"status\":\"pending\"") != NULL,
          "draft captions carry translation pending");
    check(strstr(jsonl, "\"event\":\"translated\"") != NULL,
          "the JSONL records translation requests");

    bool refined_sources = true;
    for (int index = 0; index < translator.calls && index < 64; index++)
        if (translator.sources[index][0] != 'R') refined_sources = false;
    check(refined_sources, "correction translates refined text, never a Whistle draft");

    bool unique_calls = true;
    for (int left = 0; left < translator.calls && left < 64; left++)
        for (int right = left + 1; right < translator.calls && right < 64; right++)
            if (!strcmp(translator.sources[left], translator.sources[right]))
                unique_calls = false;
    check(unique_calls, "identical refined text is not translated twice");

    translated_event_t events[128];
    int event_count = collect_translated_events(jsonl, events, 128);
    bool every_turn = true;
    for (int position = 0; position < turns.count; position++) {
        const ascolto_live_turn_t *turn = &turns.turns[position];
        if (turn->channel != ASCOLTO_CHANNEL_SYS) continue;
        bool matched = false;
        for (int index = 0; index < event_count && index < 128; index++)
            if (events[index].channel == 1 && events[index].turn == turn->ordinal &&
                !strcmp(events[index].source, turn->text))
                matched = true;
        if (!matched) every_turn = false;
    }
    check(every_turn, "every refined turn carries a translation of its final text");

    bool once_per_text = true;
    for (int left = 0; left < event_count && left < 128; left++)
        for (int right = left + 1; right < event_count && right < 128; right++)
            if (events[left].channel == events[right].channel &&
                events[left].turn == events[right].turn &&
                !strcmp(events[left].source, events[right].source))
                once_per_text = false;
    check(once_per_text, "a turn is translated once per distinct text");
    free(jsonl);
    free(md);
}

/* A failing refinement falls back to translating each draft exactly once. */
static void test_failed_refinement_translation(ascolto_whistle_t *whistle,
                                               const ascolto_audio_buffer_t *audio) {
    fake_refiner_t failing = {0};
    failing.fail = true;
    ascolto_live_refiner_t refiner = { fake_refine, &failing, "fake-refiner" };
    fake_translator_t translator = {0};
    refine_session_t session;
    ascolto_live_turns_t turns = {0};
    char *jsonl = NULL, *md = NULL;
    if (!refine_session_open_translate(&session, whistle, &refiner, true)) {
        check(0, "failed-translation runtime starts");
        return;
    }
    ascolto_live_runtime_set_translator_for_testing(session.runtime, fake_translate, &translator);
    refine_session_feed(&session, audio, 10, false);
    refine_session_close(&session, &turns, &jsonl, &md);

    check(jsonl != NULL, "failed-refinement translation writes its JSONL");
    if (!jsonl) return;
    check(translator.calls > 0, "a failed refinement falls back to the draft");
    translated_event_t events[128];
    int event_count = collect_translated_events(jsonl, events, 128);
    bool every_turn = true;
    for (int position = 0; position < turns.count; position++) {
        const ascolto_live_turn_t *turn = &turns.turns[position];
        if (turn->channel != ASCOLTO_CHANNEL_SYS) continue;
        int matching = 0;
        for (int index = 0; index < event_count && index < 128; index++)
            if (events[index].channel == 1 && events[index].turn == turn->ordinal &&
                !strcmp(events[index].source, turn->text))
                matching++;
        if (matching != 1) every_turn = false;
    }
    check(every_turn, "a failed refinement translates each draft exactly once");
    free(jsonl);
    free(md);
}

/* Opt-in smoke check against the installed turbo model and the real config
 * directory. It never downloads, selects or removes a model. */
/* Laptop speakers and microphone: the others' voice leaves the speaker and
 * comes back on the microphone a little later and quieter. The live microphone
 * lane must not caption that echo, and must still caption the user's own voice
 * spoken over it. */
#define ECHO_DELAY_SAMPLES 640
static int feed_echo_call(ascolto_whistle_t *whistle, const ascolto_audio_buffer_t *far,
                          const ascolto_audio_buffer_t *near, int repeats, int *sys_turns) {
    refine_session_t session;
    memset(&session, 0, sizeof(session));
    if (!refine_session_open(&session, whistle, NULL)) return -1;
    int total = repeats * (far->num_samples + ASCOLTO_SAMPLE_RATE);
    float *sys = calloc((size_t)total + ECHO_DELAY_SAMPLES, sizeof(float));
    float *mic = calloc((size_t)total + ECHO_DELAY_SAMPLES, sizeof(float));
    if (!sys || !mic) { free(sys); free(mic); return -1; }
    for (int repeat = 0; repeat < repeats; repeat++) {
        int base = repeat * (far->num_samples + ASCOLTO_SAMPLE_RATE);
        memcpy(sys + base, far->samples, (size_t)far->num_samples * sizeof(float));
    }
    for (int i = 0; i < total; i++) {
        mic[i + ECHO_DELAY_SAMPLES] += 0.5f * sys[i];
        if (near && repeats > 1 && i >= far->num_samples + ASCOLTO_SAMPLE_RATE &&
            i - (far->num_samples + ASCOLTO_SAMPLE_RATE) < near->num_samples)
            mic[i] += near->samples[i - (far->num_samples + ASCOLTO_SAMPLE_RATE)];
    }
    for (int position = 0; position < total; position += 320) {
        int count = total - position;
        if (count > 320) count = 320;
        ascolto_live_runtime_feed(session.runtime, ASCOLTO_CHANNEL_SYS, sys + position, count);
        ascolto_live_runtime_feed(session.runtime, ASCOLTO_CHANNEL_MIC, mic + position, count);
        usleep(3300);
    }
    free(sys);
    free(mic);
    ascolto_live_turns_t turns = {0};
    refine_session_close(&session, &turns, NULL, NULL);
    int per_channel[2] = {0, 0};
    /* The canceller learns the room during the first remote phrase; count the
       microphone turns that start after it. */
    double converged_s = (double)far->num_samples / ASCOLTO_SAMPLE_RATE;
    for (int index = 0; index < turns.count; index++) {
        bool on_mic = turns.turns[index].channel == ASCOLTO_CHANNEL_MIC;
        if (!on_mic) per_channel[0]++;
        else if (turns.turns[index].start_s >= converged_s) per_channel[1]++;
    }
    if (sys_turns) *sys_turns = per_channel[0];
    return per_channel[1];
}

static void test_live_echo(ascolto_whistle_t *whistle, const ascolto_audio_buffer_t *audio) {
    int sys_turns = 0;
    int mic_turns = feed_echo_call(whistle, audio, NULL, 4, &sys_turns);
    printf("echo only: sys_turns=%d mic_turns=%d\n", sys_turns, mic_turns);
    check(sys_turns > 0, "the others' speech is captioned on the system lane");
    check(mic_turns == 0, "after the first remote phrase, speaker echo is not captioned as the user");
    ascolto_audio_buffer_t own = {0};
    if (ascolto_wav_load("tests/fixtures/me_turn1.wav", &own) != 0) {
        check(0, "own-voice fixture loads");
        return;
    }
    mic_turns = feed_echo_call(whistle, audio, &own, 4, &sys_turns);
    printf("double talk: sys_turns=%d mic_turns=%d\n", sys_turns, mic_turns);
    check(mic_turns > 0, "the user's own voice over the echo is still captioned");
    ascolto_audio_free(&own);
}

static void test_real_turbo(ascolto_whistle_t *whistle, const ascolto_audio_buffer_t *audio) {
    const char *enabled = getenv("ASCOLTO_TEST_REAL_TURBO");
    if (!enabled || strcmp(enabled, "1")) {
        printf("[SKIP] real turbo refiner (set ASCOLTO_TEST_REAL_TURBO=1)\n");
        return;
    }
    const char *home = getenv("HOME");
    char config[1024], database[1024], model_directory[1024];
    snprintf(config, sizeof(config), "%s/.config/ascolto/config.json", home ? home : "");
    snprintf(database, sizeof(database), "%s/.config/ascolto/ascolto.sqlite3", home ? home : "");
    snprintf(model_directory, sizeof(model_directory),
             "%s/.config/ascolto/local-models/%s", home ? home : "", ASCOLTO_LIVE_REFINER_MODEL);
    if (!home || access(database, R_OK) || access(model_directory, F_OK)) {
        printf("[SKIP] real turbo refiner: %s is not installed\n", ASCOLTO_LIVE_REFINER_MODEL);
        return;
    }
    ascolto_local_models_t *models = ascolto_local_models_create(config);
    if (!models) {
        check(0, "the real model manager opens");
        return;
    }
    ascolto_local_models_snapshot_t snapshot = {0};
    for (int attempt = 0; attempt < 6000; attempt++) {
        ascolto_local_models_snapshot(models, &snapshot);
        bool scanning = false;
        for (int index = 1; index < ASCOLTO_LOCAL_MODEL_COUNT; index++)
            if (snapshot.models[index].state == ASCOLTO_MODEL_CHECKING ||
                snapshot.models[index].state == ASCOLTO_MODEL_VERIFYING)
                scanning = true;
        if (!scanning) break;
        struct timespec wait = {0, 10000000};
        nanosleep(&wait, NULL);
    }
    bool ready = false;
    for (int index = 0; index < ASCOLTO_LOCAL_MODEL_COUNT; index++)
        if (!strcmp(snapshot.models[index].id, ASCOLTO_LIVE_REFINER_MODEL) &&
            snapshot.models[index].state == ASCOLTO_MODEL_READY)
            ready = true;
    if (!ready) {
        printf("[SKIP] real turbo refiner: model is not ready and verified\n");
        ascolto_local_models_destroy(models);
        return;
    }

    ascolto_live_refiner_context_t *context = ascolto_live_refiner_create(models);
    const ascolto_live_refiner_t *interface = ascolto_live_refiner_interface(context);
    refine_session_t session;
    ascolto_live_turns_t turns = {0};
    char *jsonl = NULL, *md = NULL;
    if (!context || !interface || !refine_session_open(&session, whistle, interface)) {
        check(0, "the real turbo runtime starts");
        ascolto_live_refiner_destroy(context);
        ascolto_local_models_destroy(models);
        return;
    }
    printf("[INFO] real turbo refiner on english_sample.wav\n");
    refine_session_feed(&session, audio, 4, false);
    refine_session_close(&session, &turns, &jsonl, &md);

    int refined = 0;
    char line[8192];
    size_t offset = 0;
    while (jsonl && next_line(jsonl, &offset, line, sizeof(line))) {
        if (!strstr(line, "\"event\":\"refined\"")) continue;
        printf("%s\n", line);
        refined++;
    }
    check(jsonl != NULL, "the real turbo smoke run writes its JSONL");
    check(refined > 0, "the real turbo refiner records a corrected window");
    check(turns_all_settled(&turns), "the real turbo run settles every turn at stop");
    free(jsonl);
    free(md);
    ascolto_live_refiner_destroy(context);
    ascolto_local_models_destroy(models);
}

int main(void) {
    verify_keyword_merge();
    char directory[] = "/tmp/ascolto-live-runtime-XXXXXX";
    if (!mkdtemp(directory)) { perror("mkdtemp"); return 1; }
    ascolto_mkdir_p(directory);

    ascolto_whistle_t whistle = {0};
    check(ascolto_whistle_init(&whistle, "models/whistle.cact") == 0, "Whistle model loads");
    if (!whistle.loaded) return 1;

    ascolto_config_t config;
    ascolto_config_init_defaults(&config);
    snprintf(config.config_path, sizeof(config.config_path), "%s/config.json", directory);
    snprintf(config.output_dir, sizeof(config.output_dir), "%s", directory);
    snprintf(config.language, sizeof(config.language), "en");
    config.live_translation = true;
    check(ascolto_config_save(&config, NULL) == 0, "temporary config saves");
    ascolto_db_t *database = NULL;
    check(ascolto_storage_open(config.config_path, &database) == 0, "temporary database opens");
    if (database) {
        check(ascolto_storage_set_keywords(database, "PipeWire") == 0, "saved keyword stores");
        ascolto_db_close(database);
    }

    ascolto_live_app_t app = {0};
    pthread_mutex_init(&app.asr_lock, NULL);
    pthread_mutex_init(&app.live_lock, NULL);
    app.whistle = &whistle;
    app.config = config;
    snprintf(app.files.md_path, sizeof(app.files.md_path), "%s/transcript.md", directory);
    snprintf(app.call_meta.calendar_attendees, sizeof(app.call_meta.calendar_attendees), "%s",
             "Giulia Bianchi,Acme Robotics");

    ascolto_live_runtime_t *runtime = ascolto_live_runtime_start(&app);
    check(runtime != NULL, "live runtime starts");
    if (!runtime) return 1;
    const char *live_keywords = ascolto_live_runtime_keywords(runtime);
    check(strstr(live_keywords, "PipeWire") != NULL, "live Whistle receives the saved keyword");
    check(strstr(live_keywords, "\nGiulia Bianchi\n") != NULL &&
          strstr(live_keywords, "\nAcme Robotics") != NULL,
          "live Whistle receives the attendees on separate lines");
    check(!ascolto_live_runtime_keywords(NULL)[0], "keywords are empty without a runtime");

    ascolto_audio_buffer_t audio = {0};
    check(ascolto_wav_load("tests/fixtures/english_sample.wav", &audio) == 0,
          "English fixture loads");
    if (!audio.samples) return 1;
    /* The two sides take turns: identical simultaneous audio on both channels
       is exactly what the live echo canceller removes from the microphone. */
    static const float silent_block[320];
    for (int side = 0; side < 2; side++) {
        for (int position = 0; position < audio.num_samples; position += 320) {
            int count = audio.num_samples - position;
            if (count > 320) count = 320;
            ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_SYS,
                                      side == 0 ? audio.samples + position : silent_block, count);
            ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_MIC,
                                      side == 1 ? audio.samples + position : silent_block, count);
        }
    }
    ascolto_live_runtime_stop(runtime);

    /* The same runtime with a fake refinement model in front of it. */
    test_refinement_with_fake(&whistle, &audio);
    test_coalescing_queue(&whistle, &audio);
    test_stop_drain(&whistle, &audio);
    test_refined_translation(&whistle, &audio);
    test_failed_refinement_translation(&whistle, &audio);
    test_real_turbo(&whistle, &audio);
    test_live_echo(&whistle, &audio);
    ascolto_audio_free(&audio);

    /* The UI snapshot is a list of turns with stable IDs, not a flat buffer. */
    ascolto_live_turns_t turns = {0};
    ascolto_live_app_copy_live_state(&app, &turns, NULL, 0, NULL, NULL);
    check(turns.count > 0, "the live snapshot has turns");
    int per_channel[2] = {0, 0};
    uint32_t previous_ordinal[2] = {0, 0};
    bool drafts = true, ordered_ranges = true, non_empty = true, increasing = true;
    for (int index = 0; index < turns.count; index++) {
        const ascolto_live_turn_t *turn = &turns.turns[index];
        int channel = turn->channel == ASCOLTO_CHANNEL_MIC ? ASCOLTO_CHANNEL_MIC : ASCOLTO_CHANNEL_SYS;
        drafts = drafts && turn->state == ASCOLTO_LIVE_TURN_DRAFT;
        ordered_ranges = ordered_ranges && turn->start_s <= turn->end_s;
        non_empty = non_empty && turn->text[0] != '\0';
        increasing = increasing && turn->ordinal > previous_ordinal[channel];
        previous_ordinal[channel] = turn->ordinal;
        per_channel[channel]++;
    }
    check(drafts, "every live turn is a draft");
    check(ordered_ranges, "every live turn has start_s <= end_s");
    check(non_empty, "every live turn has text");
    /* Ordinals start at 1 and increase per channel, never reused. */
    check(increasing, "live turn ordinals increase per channel");
    check(previous_ordinal[ASCOLTO_CHANNEL_SYS] == (uint32_t)per_channel[ASCOLTO_CHANNEL_SYS],
          "the system channel numbers its turns from 1");
    check(previous_ordinal[ASCOLTO_CHANNEL_MIC] == (uint32_t)per_channel[ASCOLTO_CHANNEL_MIC],
          "the microphone channel numbers its turns from 1");
    check(per_channel[ASCOLTO_CHANNEL_SYS] > 0 && per_channel[ASCOLTO_CHANNEL_MIC] > 0,
          "both channels produce live turns");
    /* The copied turns are addressable by their ID. */
    const ascolto_live_turn_t *first = turns.count > 0 ? &turns.turns[0] : NULL;
    check(first && ascolto_live_turns_find(&turns, first->channel, first->ordinal) == first,
          "a live turn is found by its channel and ordinal");

    char jsonl_path[1024], md_path[1024];
    snprintf(jsonl_path, sizeof(jsonl_path), "%s/Live-translation/live-translation.jsonl", directory);
    snprintf(md_path, sizeof(md_path), "%s/Live-translation/live-translation.md", directory);
    char *jsonl = read_file(jsonl_path);
    char *md = read_file(md_path);
    check(jsonl != NULL, "JSONL artifact exists");
    check(md != NULL, "Markdown artifact exists");
    if (jsonl) {
        check(strstr(jsonl, "\"event\":\"live_translation\"") != NULL, "JSONL event schema");
        check(strstr(jsonl, "\"provisional\":true") != NULL, "JSONL is provisional");
        check(strstr(jsonl, "microphone") != NULL, "Whistle recognized the English fixture");
        check(strstr(jsonl, "\"translation\":") != NULL, "JSONL contains a translation object");
        check(strstr(jsonl, "\"target_language\":\"it\"") != NULL, "translation target is Italian");
        check(strstr(jsonl, "\"status\":\"ok\"") != NULL, "translation succeeded");
        check(strstr(jsonl, "\"event\":\"translated\"") == NULL,
              "without a refiner translation stays in the draft caption");
    }
    if (md) check(strstr(md, "# Live translation") != NULL, "Markdown header");
    check_markdown_turns(md, &turns, "baseline");
    free(jsonl);
    free(md);

    ascolto_whistle_free(&whistle);
    pthread_mutex_destroy(&app.asr_lock);
    pthread_mutex_destroy(&app.live_lock);
    printf("Live runtime: %d failed\n", failures);
    return failures ? 1 : 0;
}
