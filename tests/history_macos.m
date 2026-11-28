#include "ascolto.h"
#include "ascolto/json.h"
#import <Cocoa/Cocoa.h>
#import "../src/macos/settings.h"
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* Exercise the production menu builder without starting a status item, capture
 * or control server. */
@interface AscoltoMenuController : NSObject
@property(nonatomic, assign) ascolto_live_app_t *app;
@property(nonatomic, strong) NSMenu *statusMenu;
- (void)rebuildMenu;
- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender hasVisibleWindows:(BOOL)visible;
@end

static NSMenuItem *find_action(NSMenu *menu, SEL action) {
  for (NSMenuItem *item in menu.itemArray) {
    if (item.action == action)
      return item;
    NSMenuItem *nested = find_action(item.submenu, action);
    if (nested)
      return nested;
  }
  return nil;
}

int main(void) {
  @autoreleasepool {
    char directory[] = "/tmp/ascolto-history-macos-XXXXXX";
    assert(mkdtemp(directory));
    char config[512], md[512], jsonl[512], future_output[512];
    snprintf(config, sizeof(config), "%s/config.json", directory);
    snprintf(md, sizeof(md), "%s/2026-10-15_10-20-30-123456_call.md",
             directory);
    snprintf(jsonl, sizeof(jsonl), "%s/2026-10-15_10-20-30-123456_call.jsonl",
             directory);
    snprintf(future_output, sizeof(future_output), "%s/new-output", directory);
    FILE *file = fopen(config, "w");
    assert(file);
    fprintf(file,
            "{\"auto_trigger_mic\":false,\"save_audio\":false,\"language\":\"it\","
            "\"diarizer_threshold\":0.72,\"output_dir\":");
    ascolto_write_json_string(file, directory);
    fprintf(file, "}");
    fclose(file);
    file = fopen(md, "w");
    assert(file);
    fputs("# Original historical transcript\n", file);
    fclose(file);
    file = fopen(jsonl, "w");
    assert(file);
    fputs("{\"event\":\"session_start\",\"manual\":true}\n{\"event\":"
          "\"utterance\",\"channel\":\"MIC\",\"speaker\":\"ME\",\"start_s\":0."
          "1,\"end_s\":0.8,\"text\":\"Historical "
          "statement.\"}\n{\"event\":\"session_end\",\"duration_s\":1.0}\n",
          file);
    fclose(file);
    char canonical_md[4096], canonical_jsonl[4096];
    assert(realpath(md, canonical_md) && realpath(jsonl, canonical_jsonl));
    /* An earlier macOS build left the legacy cloud switches on in this store.
     * UI v2 has no switch left for them, so the upgrade must turn both off. */
    ascolto_db_t *previous = NULL;
    assert(!ascolto_storage_open(config, &previous));
    assert(!ascolto_storage_set(previous, "cloud_recap", "1"));
    assert(!ascolto_storage_set(previous, "recap_tts", "1"));
    ascolto_db_close(previous);
    char value[64];
    /* Older builds also kept both switches in the legacy JSON that bootstrap
     * adopts; the same load must retire them there too. */
    char legacy_dir[] = "/tmp/ascolto-legacy-upgrade-XXXXXX";
    assert(mkdtemp(legacy_dir));
    char legacy_config[512];
    snprintf(legacy_config, sizeof(legacy_config), "%s/config.json", legacy_dir);
    file = fopen(legacy_config, "w");
    assert(file);
    fprintf(file,
            "{\"cloud_recap\":true,\"recap_tts\":true,\"save_audio\":false,"
            "\"output_dir\":");
    ascolto_write_json_string(file, legacy_dir);
    fprintf(file, "}");
    fclose(file);
    ascolto_live_app_t upgraded;
    assert(!ascolto_live_app_init(&upgraded, NULL, legacy_config));
    assert(!upgraded.config.cloud_recap && !upgraded.config.recap_tts);
    assert(!upgraded.config.save_audio);
    ascolto_db_t *upgraded_db = NULL;
    assert(!ascolto_storage_open(legacy_config, &upgraded_db));
    assert(!ascolto_storage_get(upgraded_db, "cloud_recap", value, sizeof(value)) && !strcmp(value, "0"));
    assert(!ascolto_storage_get(upgraded_db, "recap_tts", value, sizeof(value)) && !strcmp(value, "0"));
    assert(!ascolto_storage_get(upgraded_db, "save_audio", value, sizeof(value)) && !strcmp(value, "0"));
    ascolto_db_close(upgraded_db);
    ascolto_live_app_free(&upgraded);
    for (int launch = 0; launch < 2; launch++) {
      ascolto_live_app_t app;
      assert(!ascolto_live_app_init(&app, NULL, config));
      ascolto_live_snapshot_t snapshot;
      ascolto_live_app_read_snapshot(&app, &snapshot);
      /* Both legacy cloud preferences load off, in the UI snapshot and on
       * disk, while every other preference keeps its value. */
      assert(!app.config.cloud_recap && !app.config.recap_tts);
      assert(!snapshot.config.cloud_recap && !snapshot.config.recap_tts);
      assert(!app.config.auto_trigger_mic && !app.config.save_audio);
      assert(!strcmp(app.config.language, "it"));
      assert(fabsf(app.config.diarizer_threshold - 0.72f) < 0.001f);
      assert(!strcmp(app.config.output_dir, launch ? future_output : directory));
      ascolto_db_t *stored = NULL;
      assert(!ascolto_storage_open(config, &stored));
      assert(!ascolto_storage_get(stored, "cloud_recap", value, sizeof(value)) && !strcmp(value, "0"));
      assert(!ascolto_storage_get(stored, "recap_tts", value, sizeof(value)) && !strcmp(value, "0"));
      assert(!ascolto_storage_get(stored, "auto_monitoring", value, sizeof(value)) && !strcmp(value, "0"));
      assert(!ascolto_storage_get(stored, "save_audio", value, sizeof(value)) && !strcmp(value, "0"));
      assert(!ascolto_storage_get(stored, "transcription_language", value, sizeof(value)) && !strcmp(value, "it"));
      assert(!ascolto_storage_get(stored, "diarizer_threshold", value, sizeof(value)) &&
             fabsf(strtof(value, NULL) - 0.72f) < 0.001f);
      assert(!ascolto_storage_get(stored, "output_dir", value, sizeof(value)) &&
             !strcmp(value, launch ? future_output : directory));
      ascolto_db_close(stored);
      assert(!strcmp(snapshot.current_md_path, canonical_md));
      assert(!strcmp(app.files.jsonl_path, canonical_jsonl));
      assert(snapshot.state == ASCOLTO_STATE_IDLE && !snapshot.utterances &&
             !snapshot.remote_speakers && !snapshot.mic_samples &&
             !snapshot.session_start_s);
      assert(!app.files.database_session && !app.session_generation);
      [NSApplication sharedApplication];
      [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
      AscoltoMenuController *controller = [[AscoltoMenuController alloc] init];
      controller.app = &app;
      controller.statusMenu =
          [[NSMenu alloc] initWithTitle:@"History regression"];
      controller.statusMenu.autoenablesItems = NO;
      [controller rebuildMenu];
      NSMenuItem *open =
          find_action(controller.statusMenu, @selector(onOpenLastTranscript:));
      NSMenuItem *recap =
          find_action(controller.statusMenu, @selector(onRunRecap:));
      assert(open && open.enabled && recap && recap.enabled);
      [controller performSelector:@selector(onActivity:) withObject:nil];
      AscoltoSettingsWindow* mainWindow=[controller valueForKey:@"settingsWindow"];
      NSWindow* original=mainWindow.window;
      assert(original.visible);
      [mainWindow setValue:@{} forKey:@"settings"];
      [controller performSelector:@selector(onSettings:) withObject:nil];
      assert([controller valueForKey:@"settingsWindow"]==mainWindow);
      assert(mainWindow.window==original && original.visible);
      [original miniaturize:nil];
      assert(NSApp.activationPolicy==NSApplicationActivationPolicyRegular);
      [controller applicationShouldHandleReopen:NSApp hasVisibleWindows:NO];
      assert(!original.miniaturized && original.visible && mainWindow.window==original);
      [controller performSelector:@selector(onActivity:) withObject:nil];
      NSViewController* activity=[mainWindow valueForKey:@"activity"];
      assert(activity.view.window==original);
      [mainWindow stopActivityRefresh];
      [mainWindow cancelWorker];
      [original close];
      controller.app = NULL;
      /* A changed future output directory must not hide an existing archive
       * reference. */
      if (!launch) {
        assert(!ascolto_live_app_set_output_directory(&app, future_output));
        assert(ascolto_live_app_set_output_directory(&app, "relative/path"));
        assert(!strcmp(app.config.output_dir, future_output));
      }
      ascolto_live_app_free(&app);
    }
    puts("Imported history/restart: AppKit snapshot and archive actions PASS; "
         "legacy cloud preferences retired on upgrade; live counters remain "
         "zero");
  }
  return 0;
}
