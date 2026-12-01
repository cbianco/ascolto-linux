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

int main(void) {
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
    check(ascolto_config_save(&config, NULL) == 0, "temporary config saves");

    ascolto_live_app_t app = {0};
    pthread_mutex_init(&app.asr_lock, NULL);
    pthread_mutex_init(&app.live_lock, NULL);
    app.whistle = &whistle;
    app.config = config;
    snprintf(app.files.md_path, sizeof(app.files.md_path), "%s/transcript.md", directory);

    ascolto_live_runtime_t *runtime = ascolto_live_runtime_start(&app);
    check(runtime != NULL, "live runtime starts");
    if (!runtime) return 1;

    ascolto_audio_buffer_t audio = {0};
    check(ascolto_wav_load("tests/fixtures/english_sample.wav", &audio) == 0,
          "English fixture loads");
    if (!audio.samples) return 1;
    for (int position = 0; position < audio.num_samples; position += 320) {
        int count = audio.num_samples - position;
        if (count > 320) count = 320;
        ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_SYS, audio.samples + position, count);
        ascolto_live_runtime_feed(runtime, ASCOLTO_CHANNEL_MIC, audio.samples + position, count);
        usleep(count * 1000000LL / ASCOLTO_SAMPLE_RATE);
    }
    ascolto_live_runtime_stop(runtime);
    ascolto_audio_free(&audio);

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
        char *end = NULL;
        bool mic = false, sys = false;
        for (char *line = strtok_r(jsonl, "\n", &end); line; line = strtok_r(NULL, "\n", &end)) {
            if (!strstr(line, "\"event\":\"live_translation\"")) continue;
            check(strstr(line, "\"status\":\"not_requested\"") != NULL,
                  "source-only caption records translation as disabled");
            if (!strstr(line, "microphone")) continue;
            mic |= strstr(line, "\"channel\":\"MIC\"") != NULL;
            sys |= strstr(line, "\"channel\":\"SYS\"") != NULL;
        }
        check(mic && sys, "Whistle saved the recognized fixture for each channel");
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
