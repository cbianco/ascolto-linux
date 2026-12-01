#include "ascolto.h"
#include "ascolto/filesystem.h"
#include "ascolto/offline.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    for (int position = 0; position < audio.num_samples; position += 320) {
        int count = audio.num_samples - position;
        if (count > 320) count = 320;
        ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_SYS, audio.samples + position, count);
        ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_MIC, audio.samples + position, count);
    }
    ascolto_live_runtime_stop(runtime);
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
    }
    if (md) check(strstr(md, "# Live translation") != NULL, "Markdown header");
    free(jsonl);
    free(md);

    ascolto_whistle_free(&whistle);
    pthread_mutex_destroy(&app.asr_lock);
    pthread_mutex_destroy(&app.live_lock);
    printf("Live runtime: %d failed\n", failures);
    return failures ? 1 : 0;
}
