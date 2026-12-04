#include "ascolto.h"
#include "ascolto/json.h"
#import <Cocoa/Cocoa.h>
#import <UserNotifications/UserNotifications.h>
#import "../src/macos/settings.h"
#import "../src/macos/calls.h"
#import "../src/macos/activity.h"
#import "../src/macos/history.h"
#import "../src/macos/player.h"
#import "../src/macos/strings.h"
#import "../src/macos/theme.h"
#import "../src/macos/live_panel.h"
#import "../src/macos/onboarding.h"
#import "../src/macos/ready_notifier.h"
#import "../src/macos/image_capture.h"
#include <objc/message.h>
#include <AudioToolbox/AudioToolbox.h>
#include <ImageIO/ImageIO.h>
#include <assert.h>
#include <math.h>
#include <sqlite3.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* Exercise the production menu builder without starting a status item, capture
 * or control server. */
@interface AscoltoMenuController : NSObject
@property(nonatomic, assign) ascolto_live_app_t *app;
@property(nonatomic, strong) NSMenu *statusMenu;
@property(nonatomic, strong) AscoltoOnboardingController *onboarding;
@property(nonatomic, strong) AscoltoSettingsWindow *settingsWindow;
@property(nonatomic, strong) NSPanel *quitConfirmPanel;
@property(nonatomic, assign) BOOL quitConfirmationActive;
@property(nonatomic, assign) BOOL terminationConfirmed;
@property(nonatomic, copy) void (^requestTermination)(void);
- (void)rebuildMenu;
- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender hasVisibleWindows:(BOOL)visible;
- (void)showOnboarding;
- (void)onShowOnboarding:(id)sender;
- (void)prepareSettings;
- (void)showQuitConfirmation;
- (void)confirmQuitAction:(id)sender;
- (void)cancelQuitAction:(id)sender;
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender;
@end

@interface AscoltoSettingsWindow (HistoryTesting)
- (void)layoutSharedWindow;
@end

@interface AscoltoCallsViewController (HistoryTesting)
- (void)controlTextDidChange:(NSNotification*)notification;
- (void)loadDetailFor:(AscoltoCallRecord*)call;
- (void)selectCall:(AscoltoCallRecord*)record;
- (void)refreshRecordingCard;
@end

@interface AscoltoActivityViewController (HistoryTesting)
- (void)render;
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

static void pump_run_loop(double seconds) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
  while (deadline.timeIntervalSinceNow > 0)
    [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                          beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}

static BOOL view_contains_text(NSView *view, NSString *text) {
  if ([view isKindOfClass:NSTextField.class] &&
      [[(NSTextField *)view stringValue] containsString:text]) return YES;
  if ([view isKindOfClass:NSButton.class] &&
      [[(NSButton *)view title] containsString:text]) return YES;
  for (NSView *child in view.subviews)
    if (view_contains_text(child, text)) return YES;
  return NO;
}

/* A real stereo AAC archive: local re-transcription decodes it before it
 * commits a version, so a placeholder would only exercise the error path. */
static void write_m4a_fixture(const char *path) {
  CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)path, strlen(path), false);
  assert(url);
  AudioStreamBasicDescription compressed = {.mSampleRate = 16000, .mFormatID = kAudioFormatMPEG4AAC,
      .mChannelsPerFrame = 2, .mFramesPerPacket = 1024};
  UInt32 formatSize = sizeof(compressed);
  assert(!AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, NULL, &formatSize, &compressed));
  ExtAudioFileRef file = NULL;
  assert(!ExtAudioFileCreateWithURL(url, kAudioFileM4AType, &compressed, NULL, kAudioFileFlags_EraseFile, &file));
  CFRelease(url);
  AudioStreamBasicDescription raw = {.mSampleRate = 16000, .mFormatID = kAudioFormatLinearPCM,
      .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket = 8,
      .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32};
  assert(!ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof(raw), &raw));
  float tones[8192];
  for (unsigned position = 0; position < 16000; position += 4096) {
    unsigned count = 16000 - position > 4096 ? 4096 : 16000 - position;
    for (unsigned i = 0; i < count; i++) {
      double time = (double)(position + i) / 16000;
      tones[2 * i] = (float)(.2 * sin(2 * M_PI * 440 * time));
      tones[2 * i + 1] = (float)(.6 * sin(2 * M_PI * 880 * time));
    }
    AudioBufferList buffers = {.mNumberBuffers = 1,
        .mBuffers = {{.mNumberChannels = 2, .mDataByteSize = count * 8, .mData = tones}}};
    assert(!ExtAudioFileWrite(file, count, &buffers));
  }
  assert(!ExtAudioFileDispose(file));
}

static void write_text(const char *path, const char *text) {
  FILE *file = fopen(path, "w");
  assert(file);
  fputs(text, file);
  fclose(file);
}

static sqlite3 *open_database(const char *directory) {
  char path[600];
  snprintf(path, sizeof(path), "%s/ascolto.sqlite3", directory);
  sqlite3 *db = NULL;
  assert(sqlite3_open(path, &db) == SQLITE_OK);
  return db;
}

static int64_t insert_session(sqlite3 *db, const char *title, int64_t started,
                              int64_t ended, const char *metadata) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO sessions(started_at_ms,ended_at_ms,state,capture_backend,"
      "call_title,source_app,vocabulary_snapshot_json,metadata_json) "
      "VALUES(?1,?2,'completed','coreaudio',?3,'Fixture','[]',?4)",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, started);
  if (ended) sqlite3_bind_int64(statement, 2, ended);
  else sqlite3_bind_null(statement, 2);
  sqlite3_bind_text(statement, 3, title, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 4, metadata ? metadata : "{}", -1, SQLITE_TRANSIENT);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  return sqlite3_last_insert_rowid(db);
}

static void insert_artifact(sqlite3 *db, int64_t session, const char *kind,
                            const char *path, const char *state) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO artifacts(session_id,kind,path,state,created_at_ms) "
      "VALUES(?1,?2,?3,?4,?5)", -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_text(statement, 2, kind, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 3, path, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 4, state, -1, SQLITE_TRANSIENT);
  sqlite3_bind_int64(statement, 5, ascolto_db_now_ms());
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
}

static int64_t insert_speaker(sqlite3 *db, int64_t session, const char *label) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO speakers(session_id,channel,label) VALUES(?1,'SYS',?2)",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_text(statement, 2, label, -1, SQLITE_TRANSIENT);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  return sqlite3_last_insert_rowid(db);
}

static void insert_utterance(sqlite3 *db, int64_t session, int64_t speaker,
                             int64_t start_ms, int64_t end_ms, const char *text) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO utterances(session_id,speaker_id,channel,start_ms,end_ms,"
      "text,language) VALUES(?1,?2,'SYS',?3,?4,?5,'it')",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_int64(statement, 2, speaker);
  sqlite3_bind_int64(statement, 3, start_ms);
  sqlite3_bind_int64(statement, 4, end_ms);
  sqlite3_bind_text(statement, 5, text, -1, SQLITE_TRANSIENT);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
}

static int scalar(sqlite3 *db, const char *query) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db, query, -1, &statement, NULL) == SQLITE_OK);
  int step = sqlite3_step(statement);
  if (step != SQLITE_ROW) fprintf(stderr, "scalar failed (%d %s): %s\n", step, sqlite3_errmsg(db), query);
  assert(step == SQLITE_ROW);
  int value = sqlite3_column_int(statement, 0);
  sqlite3_finalize(statement);
  return value;
}

static int64_t local_ms(int year, int month, int day, int hour, int minute) {
  NSDateComponents *components = [[NSDateComponents alloc] init];
  components.year = year; components.month = month; components.day = day;
  components.hour = hour; components.minute = minute;
  NSDate *date = [NSCalendar.currentCalendar dateFromComponents:components];
  return (int64_t)llround(date.timeIntervalSince1970 * 1000.0);
}

static int64_t local_day_ms(int offset_days, int hour, int minute) {
  NSCalendar *calendar = NSCalendar.currentCalendar;
  NSDate *day = [calendar dateByAddingUnit:NSCalendarUnitDay value:offset_days
                                    toDate:NSDate.date options:0];
  NSDateComponents *components = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay
                                             fromDate:day];
  components.hour = hour;
  components.minute = minute;
  return (int64_t)llround([calendar dateFromComponents:components].timeIntervalSince1970 * 1000.0);
}

/* The design's "Questa settimana" sample: Wednesday afternoon when the current
 * week still has a day before yesterday, otherwise the latest such day. Monday
 * and Tuesday have no earlier day in their week, so they return 0. */
static int64_t this_week_ms(int hour, int minute) {
  NSCalendar *calendar = NSCalendar.currentCalendar;
  NSDate *now = NSDate.date;
  NSDate *weekStart = nil;
  if (![calendar rangeOfUnit:NSCalendarUnitWeekOfYear startDate:&weekStart interval:NULL forDate:now]) return 0;
  NSInteger todayIndex = [calendar components:NSCalendarUnitDay fromDate:weekStart toDate:now options:0].day;
  NSInteger startWeekday = [calendar component:NSCalendarUnitWeekday fromDate:weekStart];
  NSInteger wednesdayIndex = (4 - startWeekday + 7) % 7;
  NSInteger index = wednesdayIndex < todayIndex - 1 ? wednesdayIndex : todayIndex - 2;
  if (index < 0) return 0;
  NSDate *day = [calendar dateByAddingUnit:NSCalendarUnitDay value:index toDate:weekStart options:0];
  NSDateComponents *components = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:day];
  components.hour = hour;
  components.minute = minute;
  return (int64_t)llround([calendar dateFromComponents:components].timeIntervalSince1970 * 1000.0);
}

/* AppKit does not cache the off-screen content view of a window, so compose the
 * sidebar and the Call page from their own caches. */
static NSData *shared_window_png(AscoltoSettingsWindow *controller) {
  NSView *sidebar = [controller valueForKey:@"sidebar"], *page = [controller valueForKey:@"page"];
  [sidebar layoutSubtreeIfNeeded];
  [page layoutSubtreeIfNeeded];
  NSSize size = NSMakeSize(NSWidth(sidebar.bounds) + NSWidth(page.bounds), MAX(NSHeight(sidebar.bounds), NSHeight(page.bounds)));
  NSBitmapImageRep *left = [sidebar bitmapImageRepForCachingDisplayInRect:sidebar.bounds];
  [sidebar cacheDisplayInRect:sidebar.bounds toBitmapImageRep:left];
  NSBitmapImageRep *right = [page bitmapImageRepForCachingDisplayInRect:page.bounds];
  [page cacheDisplayInRect:page.bounds toBitmapImageRep:right];
  NSBitmapImageRep *out = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:size.width pixelsHigh:size.height
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:out];
  [[NSColor windowBackgroundColor] setFill];
  NSRectFill(NSMakeRect(0, 0, size.width, size.height));
  [left drawInRect:NSMakeRect(0, size.height - NSHeight(sidebar.bounds), NSWidth(sidebar.bounds), NSHeight(sidebar.bounds))];
  [right drawInRect:NSMakeRect(NSWidth(sidebar.bounds), size.height - NSHeight(page.bounds), NSWidth(page.bounds), NSHeight(page.bounds))
           fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
  [NSGraphicsContext restoreGraphicsState];
  return [out representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

static NSArray<NSView*> *list_entries(id calls) {
  NSStackView *stack = [calls valueForKey:@"listStack"];
  return stack.arrangedSubviews;
}

static NSArray<NSView*> *call_cards(id calls) {
  NSMutableArray<NSView*> *cards = [NSMutableArray array];
  for (NSView *view in list_entries(calls))
    if ([view.identifier hasPrefix:@"call:"]) [cards addObject:view];
  return cards;
}

static void wait_for_call_list(AscoltoCallsViewController *calls) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
  while ([[calls valueForKey:@"loading"] boolValue] && deadline.timeIntervalSinceNow > 0) pump_run_loop(.02);
  assert(![[calls valueForKey:@"loading"] boolValue]);
}

static void search_calls(AscoltoCallsViewController *calls, NSString *text) {
  NSTextField *search = [calls valueForKey:@"search"];
  search.stringValue = text ?: @"";
  [calls controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:search]];
  wait_for_call_list(calls);
}

/* One call, one row: a local retranscription version links to its source
 * session and must not add another card. */
static int64_t seed_calls(const char *directory, int64_t *week_session) {
  sqlite3 *db = open_database(directory);
  char design[600], design_v2[600], design_recap[600], retro[600], sync[600], planning_recap[600];
  snprintf(design, sizeof(design), "%s/design-review.md", directory);
  snprintf(design_v2, sizeof(design_v2), "%s/design-review-v2.md", directory);
  snprintf(design_recap, sizeof(design_recap), "%s/design-review-recap.md", directory);
  snprintf(retro, sizeof(retro), "%s/retro-plan.md", directory);
  snprintf(sync, sizeof(sync), "%s/sync-prodotto.md", directory);
  snprintf(planning_recap, sizeof(planning_recap), "%s/planning-recap.md", directory);
  write_text(design, "# Design review\nParliamo del budget per il lancio.\n");
  write_text(design_v2, "# Design review\nQuesta è la versione riveduta del testo.\n");
  write_text(design_recap, "# Riassunto\n");
  write_text(retro, "# Retrospettiva\nNessuna eccezione.\n");
  write_text(sync, "# Sync\nRilascio confermato.\n");
  write_text(planning_recap, "# Riassunto\n");

  /* Recent calls keep no transcript, so the imported 2026-10-15 transcript
   * remains the newest archive shortcut while Oggi/Ieri stay real day headings. */
  int64_t today = local_day_ms(0, 9, 15);
  int64_t yesterday = local_day_ms(-1, 16, 45);
  int64_t week = this_week_ms(15, 0);
  int64_t older = local_ms(2026, 10, 5, 15, 0);
  int64_t older_morning = local_ms(2026, 10, 5, 9, 0);
  int64_t earliest = local_ms(2026, 10, 1, 9, 15);

  /* The preview needs the design's long "Questa settimana" card with its
   * recap; a recap artifact does not change the newest transcript shortcut. */
  *week_session = 0;
  if (week > 0) {
    *week_session = insert_session(db, "Pianificazione del rilascio beta e piano di rollback",
                                   week, week + 47 * 60000, NULL);
    for (int index = 1; index <= 6; index++) {
      char label[8];
      snprintf(label, sizeof(label), "S%d", index);
      insert_speaker(db, *week_session, label);
    }
    insert_artifact(db, *week_session, "recap_md", planning_recap, "ready");
  }

  int64_t standup = insert_session(db, "Standup", today, today + 9 * 60000, NULL);
  for (int index = 1; index <= 4; index++) {
    char label[8];
    snprintf(label, sizeof(label), "S%d", index);
    insert_speaker(db, standup, label);
  }

  int64_t demo = insert_session(db, "Demo cliente", yesterday, yesterday + 32 * 60000, NULL);
  for (int index = 1; index <= 5; index++) {
    char label[8];
    snprintf(label, sizeof(label), "S%d", index);
    insert_speaker(db, demo, label);
  }

  int64_t parent = insert_session(db, "Design review", older_morning, older_morning + 24 * 60000, NULL);
  insert_artifact(db, parent, "transcript_md", design, "ready");
  insert_artifact(db, parent, "recap_md", design_recap, "ready");
  insert_speaker(db, parent, "S1");
  insert_speaker(db, parent, "S2");
  int64_t speaker = insert_speaker(db, parent, "S3");
  insert_speaker(db, parent, "S4");
  insert_utterance(db, parent, speaker, 1000, 4000, "Parliamo del budget per il lancio.");
  char metadata[128];
  snprintf(metadata, sizeof(metadata),
           "{\"native_transcription_source_session\":%lld}", (long long)parent);
  int64_t version = insert_session(db, "Design review", older_morning, older_morning + 24 * 60000, metadata);
  insert_artifact(db, version, "transcript_md", design_v2, "ready");
  int64_t version_speaker = insert_speaker(db, version, "S1");
  insert_utterance(db, version, version_speaker, 1000, 4000, "Questa è la versione riveduta del testo.");

  int64_t retro_call = insert_session(db, "Retrospettiva trimestrale",
                                      older, older + 47 * 60000, NULL);
  insert_artifact(db, retro_call, "transcript_md", retro, "ready");
  int64_t retro_speaker = insert_speaker(db, retro_call, "S1");
  for (int index = 2; index <= 6; index++) {
    char label[8];
    snprintf(label, sizeof(label), "S%d", index);
    insert_speaker(db, retro_call, label);
  }
  insert_utterance(db, retro_call, retro_speaker, 1000, 4000, "Nessuna eccezione.");

  int64_t sync_call = insert_session(db, "Sync prodotto", earliest, earliest + 18 * 60000, NULL);
  insert_artifact(db, sync_call, "transcript_md", sync, "ready");
  insert_speaker(db, sync_call, "S1");
  insert_speaker(db, sync_call, "S2");
  insert_speaker(db, sync_call, "S3");
  sqlite3_close(db);
  return version;
}

/* Round controls must be drawn as circles, not as the bezel-padded frame. */
static void assert_round(NSView *button) {
  assert(button);
  [button.superview layoutSubtreeIfNeeded];
  assert(fabs(NSWidth(button.frame) - NSHeight(button.frame)) < 0.5);
}

static NSView *view_with_identifier(NSView *view, NSString *identifier) {
  if ([view.identifier isEqual:identifier])
    return view;
  for (NSView *child in view.subviews) {
    NSView *found = view_with_identifier(child, identifier);
    if (found)
      return found;
  }
  return nil;
}

static void collect_views_with_identifier(NSView *view, NSString *identifier,
                                          NSMutableArray<NSView *> *out) {
  if ([view.identifier isEqual:identifier])
    [out addObject:view];
  for (NSView *child in view.subviews)
    collect_views_with_identifier(child, identifier, out);
}

static NSColor *search_highlight_at(NSView *view, NSString *needle) {
  if (![view isKindOfClass:NSTextField.class])
    return nil;
  NSAttributedString *text = [(NSTextField *)view attributedStringValue];
  NSRange found = [text.string rangeOfString:needle];
  if (found.location == NSNotFound)
    return nil;
  return [text attribute:NSBackgroundColorAttributeName
                atIndex:found.location
         effectiveRange:NULL];
}

static BOOL view_has_text(NSView *view, NSString *text) {
  if ([view isKindOfClass:NSTextField.class] &&
      [[(NSTextField *)view stringValue] containsString:text])
    return YES;
  if ([view isKindOfClass:NSButton.class] &&
      ([[(NSButton *)view title] containsString:text] ||
       [[(NSButton *)view attributedTitle].string containsString:text]))
    return YES;
  for (NSView *child in view.subviews)
    if (view_has_text(child, text))
      return YES;
  return NO;
}

static BOOL live_panel_at_bottom(NSScrollView *scroll) {
  CGFloat maximum = MAX(0, NSHeight(scroll.documentView.frame) - NSHeight(scroll.contentView.bounds));
  return NSMinY(scroll.contentView.bounds) >= maximum - 2;
}

/* Write the real panel content at the design size so it can be compared with
 * the reference screenshots. */
static void write_panel_preview(AscoltoLivePanel *live, NSString *directory,
                                NSString *name) {
  NSPanel *panel = live.panel;
  NSView *content = panel.contentView;
  [content layoutSubtreeIfNeeded];
  [panel displayIfNeeded];
  [content displayIfNeeded];
  assert(NSWidth(content.bounds) == 420 && NSHeight(content.bounds) == 560);
  NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:NULL
                    pixelsWide:420
                    pixelsHigh:560
                 bitsPerSample:8
               samplesPerPixel:4
                      hasAlpha:YES
                      isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace
                   bytesPerRow:0
                  bitsPerPixel:0];
  [content cacheDisplayInRect:content.bounds toBitmapImageRep:bitmap];
  NSString *path = [directory stringByAppendingPathComponent:name];
  assert([[bitmap representationUsingType:NSBitmapImageFileTypePNG
                              properties:@{}] writeToFile:path atomically:YES]);
}

static void append_live_turn_state(ascolto_live_app_t *app, int index, bool settled) {
  char original[128], translation[128];
  snprintf(original, sizeof(original), "English sentence %d about the rollback.", index);
  snprintf(translation, sizeof(translation), "Frase italiana %d sul rollback.", index);
  pthread_mutex_lock(&app->live_lock);
  uint32_t ordinal = ascolto_live_turns_append(&app->live_turns, ASCOLTO_CHANNEL_SYS,
                                               (double)index, (double)index + 2.0, "en",
                                               original, translation);
  ascolto_live_turn_t *turn = ascolto_live_turns_find(&app->live_turns, ASCOLTO_CHANNEL_SYS,
                                                       ordinal);
  if (turn) turn->settled = settled;
  pthread_mutex_unlock(&app->live_lock);
}

/* Fixture turns are final captions; the previews add one draft so both colours
 * are visible. */
static void append_live_turn(ascolto_live_app_t *app, int index) {
  append_live_turn_state(app, index, true);
}

static void append_draft_live_turn(ascolto_live_app_t *app, int index) {
  append_live_turn_state(app, index, false);
}

/* A committed turn in an explicit language: the call detail header names the
 * language of the call, not the current transcription default. */
static void insert_utterance_lang(sqlite3 *db, int64_t session, int64_t speaker,
                                  int64_t start_ms, int64_t end_ms, const char *text,
                                  const char *language) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO utterances(session_id,speaker_id,channel,start_ms,end_ms,"
      "text,language) VALUES(?1,?2,'SYS',?3,?4,?5,?6)",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_int64(statement, 2, speaker);
  sqlite3_bind_int64(statement, 3, start_ms);
  sqlite3_bind_int64(statement, 4, end_ms);
  sqlite3_bind_text(statement, 5, text, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 6, language, -1, SQLITE_TRANSIENT);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
}

/* The design's call detail sample: an English call today with four
 * participants, a saved recording, transcript, summary and live translation. */
static int64_t seed_detail_call(const char *directory, int64_t *files_session) {
  NSString *root = @(directory);
  NSString *folder = [root stringByAppendingPathComponent:@"detail-call"];
  NSString *audio = [folder stringByAppendingPathComponent:@"Audio/recording.m4a"];
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *recap = [folder stringByAppendingPathComponent:@"recap.md"];
  NSString *translation = [folder stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
  NSFileManager *files = NSFileManager.defaultManager;
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Audio"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Live-translation"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_m4a_fixture(audio.fileSystemRepresentation);
  write_text(transcript.fileSystemRepresentation,
      "# Trascrizione\n\n[00:12] Luca: We should ship the beta next week.\n"
      "[00:41] Luca: I need to test the rollback first.\n");
  write_text(recap.fileSystemRepresentation,
      "# Meeting recap\n\nStatus: final. Verify notes against the local transcript.\n\n"
      "## Summary\n\nLa migrazione è quasi completa. Il team ha deciso "
      "di testare il rollback prima del rilascio della beta. [00:12\xE2\x80\x93"
      "00:40 SPEAKER_1; local]\n\n## Decisions\n\n"
      "- Rilasciare la beta la prossima settimana. [00:12\xE2\x80\x93"
      "00:40 SPEAKER_1; local]\n- Testare il rollback prima del deploy.\n\n"
      "## Actions\n\n- Preparare il piano di rollback \xE2\x80\x94 Owner: Luca; due: 12 "
      "[00:41\xE2\x80\x93" "01:02 SPEAKER_1; local]\n"
      "- Inviare la demo al cliente \xE2\x80\x94 Owner: Sara; due: 16\n\n"
      "## Open questions\n\n- Serve più tempo per i test di carico?\n");
  /* The runtime was enabled, so the header exists, but no caption ever
   * succeeded: this must not read as a completed translation. */
  write_text(translation.fileSystemRepresentation,
      "{\"event\":\"live_translation_start\",\"provisional\":true}\n");

  NSString *other = [root stringByAppendingPathComponent:@"files-call"];
  NSString *note = [other stringByAppendingPathComponent:@"note-cantiere.md"];
  assert([files createDirectoryAtPath:other withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_text(note.fileSystemRepresentation, "# Cantiere\n\nSopralluogo confermato.\n");

  sqlite3 *db = open_database(directory);
  /* The calendar's attendees are what the speaker rename suggests. */
  int64_t session = insert_session(db, "Design review", local_day_ms(0, 14, 30),
                                   local_day_ms(0, 14, 54),
                                   "{\"local_model\":\"whistle\","
                                   "\"attendees\":\"Luca,Sara,Elena\"}");
  int64_t me = insert_speaker(db, session, "ME");
  int64_t luca = insert_speaker(db, session, "SPEAKER_1");
  int64_t elena = insert_speaker(db, session, "SPEAKER_2");
  int64_t sara = insert_speaker(db, session, "SPEAKER_3");
  insert_utterance_lang(db, session, luca, 12000, 16000,
                        "We should ship the beta next week.", "en");
  /* Ticket 05: the design's five turns, inserted out of time order so the
   * Transcript tab has to sort them and a speaker returns a second time. */
  insert_utterance_lang(db, session, sara, 92000, 97000,
                        "I can send the client demo on Tuesday.", "en");
  insert_utterance_lang(db, session, me, 41000, 46000,
                        "I need to test the rollback first.", "en");
  insert_utterance_lang(db, session, luca, 108000, 112000,
                        "Great, let's lock that in.", "en");
  insert_utterance_lang(db, session, elena, 65000, 70000,
                        "Let's make a decision by Friday.", "en");
  /* The cloud worker needs the exported JSONL beside the readable audio. */
  NSString *transcriptJSONL = [folder stringByAppendingPathComponent:@"transcript.jsonl"];
  write_text(transcriptJSONL.fileSystemRepresentation,
      "{\"event\":\"utterance\",\"channel\":\"SYS\",\"speaker\":\"Luca\","
      "\"start_s\":12,\"end_s\":16,\"text\":\"We should ship the beta next week.\"}\n");
  insert_artifact(db, session, "audio_m4a", audio.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "transcript_jsonl", transcriptJSONL.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "recap_md", recap.fileSystemRepresentation, "ready");

  /* One recorded artifact points at a deleted file: the details column must
   * list only files that exist. */
  int64_t stale = insert_session(db, "Cantiere sito", local_day_ms(0, 12, 10),
                                 local_day_ms(0, 12, 28), NULL);
  int64_t surveyor = insert_speaker(db, stale, "ME");
  int64_t foreman = insert_speaker(db, stale, "SPEAKER_1");
  /* Kept turns without a kept recording: the Transcript tab reads them and
   * says the audio was not kept instead of offering controls. */
  insert_utterance(db, stale, surveyor, 7000, 11000,
                   "Il sopralluogo e' confermato per giovedi'.");
  insert_utterance(db, stale, foreman, 24000, 28000,
                   "Porto io le planimetrie aggiornate.");
  insert_artifact(db, stale, "transcript_md", note.fileSystemRepresentation, "ready");
  NSString *missing = [other stringByAppendingPathComponent:@"recap-cantiere.md"];
  insert_artifact(db, stale, "recap_md", missing.fileSystemRepresentation, "ready");
  sqlite3_close(db);
  *files_session = stale;
  return session;
}

/* Readiness after capture: the card follows the post-call job and the audio
 * compression, and the notifier says once when the call is ready or failed. */
static void set_job(sqlite3 *db, int64_t session, const char *state, int64_t processed,
                    int64_t total) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO native_transcription_jobs(session_id,state,model_id,language,keywords,"
      "diarizer_threshold,mic_path,sys_path,sample_count,processed_frames,queued_at_ms,owner,"
      "started_at_ms,finished_at_ms) VALUES(?1,?2,'fixture-model','it','',0.7,'/tmp/m.f32',"
      "'/tmp/s.f32',?4,?3,1,CASE WHEN ?2='running' THEN 'fixture' END,"
      "CASE WHEN ?2<>'queued' THEN 1 END,"
      "CASE WHEN ?2 IN ('completed','failed','cancelled') THEN 2 END) "
      "ON CONFLICT(session_id) DO UPDATE SET state=excluded.state,"
      "processed_frames=excluded.processed_frames,sample_count=excluded.sample_count,"
      "owner=excluded.owner,started_at_ms=excluded.started_at_ms,"
      "finished_at_ms=excluded.finished_at_ms", -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_text(statement, 2, state, -1, SQLITE_TRANSIENT);
  sqlite3_bind_int64(statement, 3, processed);
  sqlite3_bind_int64(statement, 4, total);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
}

static void set_audio_state(sqlite3 *db, int64_t session, const char *state) {
  char query[200];
  snprintf(query, sizeof(query), "UPDATE artifacts SET state='%s' WHERE session_id=%lld"
           " AND kind IN ('audio_mic_flac','audio_sys_flac')", state, (long long)session);
  assert(sqlite3_exec(db, query, NULL, NULL, NULL) == SQLITE_OK);
}

static NSString *card_meta(AscoltoCallsViewController *calls, int64_t session) {
  [calls reload];
  pump_run_loop(0.4);
  NSString *identifier = [NSString stringWithFormat:@"call:%lld", (long long)session];
  for (NSView *card in call_cards(calls))
    if ([card.identifier isEqual:identifier]) return card.accessibilityValue ?: @"";
  return nil;
}

static void test_call_readiness(void) {
  [NSApplication sharedApplication];
  char directory[] = "/tmp/ascolto-ready-XXXXXX";
  assert(mkdtemp(directory));
  char config[600];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  ascolto_db_t *store = NULL;
  assert(!ascolto_storage_open(config, &store));
  ascolto_db_close(store);
  sqlite3 *db = open_database(directory);
  int64_t now = ascolto_db_now_ms();
  int64_t call = insert_session(db, "Weekly sync", now - 3600000, now - 60000, NULL);
  int64_t broken = insert_session(db, "Broken sync", now - 7200000, now - 5400000, NULL);
  int64_t version = insert_session(db, "Weekly sync", now - 3600000, now - 60000,
      [[NSString stringWithFormat:@"{\"native_transcription_source_session\":%lld}",
        (long long)call] UTF8String]);
  NSString *mic = [@(directory) stringByAppendingPathComponent:@"microphone.m4a"];
  NSString *side = [@(directory) stringByAppendingPathComponent:@"call.m4a"];
  insert_artifact(db, call, "audio_mic_flac", mic.fileSystemRepresentation, "pending");
  insert_artifact(db, call, "audio_sys_flac", side.fileSystemRepresentation, "pending");
  set_job(db, call, "queued", 0, 0);
  set_job(db, broken, "running", 10, 100);
  set_job(db, version, "running", 10, 100);

  AscoltoCallsViewController *calls = [AscoltoCallsViewController new];
  NSString *configPath = @(config);
  calls.snapshot = ^NSDictionary * { return @{@"configPath": configPath}; };
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1080, 720)
      styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
  window.contentViewController = calls;

  __block NSMutableArray<NSArray *> *posted = [NSMutableArray array];
  AscoltoReadyNotifier *notifier = [[AscoltoReadyNotifier alloc] initWithConfigPath:configPath
      post:^(int64_t session, NSString *title, BOOL failed) {
        [posted addObject:@[@(session), title ?: @"", @(failed)]];
      }];
  notifier.interval = 0;
  [notifier watchSession:call];
  [notifier watchSession:broken];
  [notifier watchSession:version];
  void (^settle)(void) = ^{
    for (int i = 0; i < 4; i++) { [notifier poll]; pump_run_loop(0.1); }
  };

  /* Waiting: the card says so, and nothing is posted yet. */
  assert([card_meta(calls, call) containsString:@"In attesa di trascrizione"]);
  settle();
  assert(posted.count == 0 && notifier.watchedCount == 2);

  /* Transcribing: the sealed sample count gives the share. */
  set_job(db, call, "running", 420, 1000);
  assert([card_meta(calls, call) containsString:@"Trascrizione 42%"]);
  settle();
  assert(posted.count == 0);

  /* The transcript is done but the audio is still being compressed. */
  set_job(db, call, "completed", 1000, 1000);
  assert([card_meta(calls, call) containsString:@"Compressione audio"]);
  settle();
  assert(posted.count == 0);

  /* Ready: the card shows the archive state and one notification says so. */
  set_audio_state(db, call, "ready");
  NSString *meta = card_meta(calls, call);
  assert(meta && ![meta containsString:@"Compressione"] && ![meta containsString:@"Trascrizione 1"]);
  settle();
  assert(posted.count == 1);
  assert([posted[0][0] longLongValue] == call && [posted[0][1] isEqual:@"Weekly sync"]);
  assert(![posted[0][2] boolValue]);
  [notifier watchSession:call];
  settle();
  assert(posted.count == 1);

  /* A completed transcript can have failed audio, or deliberately have no audio. */
  for (int save = 0; save <= 1; ++save) {
    int64_t session = insert_session(db, save ? "Audio failure" : "Transcript only", now - 10000, now - 5000, NULL);
    set_job(db, session, "completed", 100, 100);
    if (save) {
      insert_artifact(db, session, "audio_mic_flac", "/fixture/failed-mic", "failed");
      insert_artifact(db, session, "audio_sys_flac", "/fixture/failed-sys", "failed");
    }
    assert([card_meta(calls, session) containsString:@"Salvataggio audio non riuscito"] == (BOOL)save);
    [notifier watchSession:session];
    settle();
    assert([posted.lastObject[0] longLongValue] == session && [posted.lastObject[2] boolValue] == (BOOL)save);
    [posted removeLastObject];
  }

  /* A failed transcription is said too, as a failure. */
  set_job(db, broken, "failed", 10, 100);
  settle();
  assert(posted.count == 2 && [posted[1][0] longLongValue] == broken && [posted[1][2] boolValue]);
  assert(notifier.watchedCount == 0);
  set_job(db, broken, "running", 0, 100);
  [notifier watchRetry:broken];
  settle();
  assert(posted.count == 2);
  set_job(db, broken, "completed", 100, 100);
  settle();
  assert(posted.count == 3 && [posted.lastObject[0] longLongValue] == broken && ![posted.lastObject[2] boolValue]);
  [notifier watchSession:broken];
  settle();
  assert(posted.count == 3);
  sqlite3_close(db);
  window.contentViewController = nil;
}


static NSView *detail_card_for(AscoltoCallsViewController *calls, int64_t session) {
  NSString *identifier = [NSString stringWithFormat:@"call:%lld", (long long)session];
  for (NSView *card in call_cards(calls))
    if ([card.identifier isEqual:identifier]) return card;
  return nil;
}

static void open_detail_card(AscoltoCallsViewController *calls, int64_t session) {
  NSView *card = detail_card_for(calls, session);
  assert(card);
  NSClickGestureRecognizer *click = (NSClickGestureRecognizer *)card.gestureRecognizers.firstObject;
  assert(click && click.target && click.action);
  [NSApp sendAction:click.action to:click.target from:card];
}

static void click_tab(NSView *detail, NSString *identifier) {
  NSButton *button = (NSButton *)view_with_identifier(detail, identifier);
  assert(button);
  [button performClick:nil];
}

static AscoltoCallDetail *load_version(NSString *config, int64_t call, int64_t version) {
  __block AscoltoCallDetail *detail = nil;
  AscoltoLoadCallDetailVersion(config, call, version, ^(AscoltoCallDetail *loaded) { detail = loaded; });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!detail && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  assert(detail);
  return detail;
}

/* A call retranscribed on this Mac shows its newest completed version, lists
 * every transcript in a menu and switches back to the first one; a version
 * still running or without turns is not offered. */
static int64_t seed_recap_job(sqlite3 *db, int64_t session);
static void insert_job_artifact(sqlite3 *db, int64_t session, int64_t job, const char *kind, const char *path);
static void wait_for(BOOL (^condition)(void));

static void test_transcript_versions(void) {
  [NSApplication sharedApplication];
  char directory[] = "/tmp/ascolto-versions-XXXXXX";
  assert(mkdtemp(directory));
  char config[600];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  ascolto_db_t *store = NULL;
  assert(!ascolto_storage_open(config, &store));
  ascolto_db_close(store);
  sqlite3 *db = open_database(directory);
  int64_t now = ascolto_db_now_ms();
  int64_t call = insert_session(db, "Versioned sync", now - 3600000, now - 60000, NULL);
  set_job(db, call, "completed", 100, 100);
  insert_utterance(db, call, insert_speaker(db, call, "SPEAKER_1"), 0, 1000, "Testo originale");
  NSString *child = [NSString stringWithFormat:@"{\"native_transcription_source_session\":%lld}", (long long)call];
  int64_t first = insert_session(db, "Versioned sync", now - 3600000, now - 60000, child.UTF8String);
  set_job(db, first, "completed", 100, 100);
  insert_utterance(db, first, insert_speaker(db, first, "SPEAKER_1"), 0, 1000, "Prima versione");
  int64_t second = insert_session(db, "Versioned sync", now - 3600000, now - 60000, child.UTF8String);
  set_job(db, second, "completed", 100, 100);
  insert_utterance(db, second, insert_speaker(db, second, "SPEAKER_1"), 0, 1000, "Seconda versione");
  int64_t running = insert_session(db, "Versioned sync", now - 3600000, now - 60000, child.UTF8String);
  set_job(db, running, "running", 10, 100);
  insert_utterance(db, running, insert_speaker(db, running, "SPEAKER_1"), 0, 1000, "In corso");
  int64_t empty = insert_session(db, "Versioned sync", now - 3600000, now - 60000, child.UTF8String);
  set_job(db, empty, "completed", 100, 100);
  int64_t plain = insert_session(db, "Plain sync", now - 7200000, now - 5400000, NULL);
  insert_utterance(db, plain, insert_speaker(db, plain, "SPEAKER_1"), 0, 1000, "Solo originale");
  NSMutableDictionary<NSNumber *,NSString *> *files = [NSMutableDictionary dictionary];
  for (NSNumber *session in @[@(call), @(second)]) {
    NSString *folder = [@(directory) stringByAppendingPathComponent:session.stringValue];
    assert([NSFileManager.defaultManager createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Data"]
        withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *md = [folder stringByAppendingPathComponent:@"transcript.md"];
    NSString *trace = [folder stringByAppendingPathComponent:@"Data/transcript.jsonl"];
    write_text(md.fileSystemRepresentation, session.longLongValue == call ? "Testo originale" : "Seconda versione");
    write_text(trace.fileSystemRepresentation, "{}");
    insert_artifact(db, session.longLongValue, "transcript_md", md.fileSystemRepresentation, "ready");
    insert_artifact(db, session.longLongValue, "transcript_jsonl", trace.fileSystemRepresentation, "ready");
    files[session] = md;
  }
  NSString *recap = [@(directory) stringByAppendingPathComponent:@"recap.md"];
  write_text(recap.fileSystemRepresentation, "Version summary");
  int64_t recapJob = seed_recap_job(db, call);
  insert_job_artifact(db, call, recapJob, "recap_md", recap.fileSystemRepresentation);
  char *source = sqlite3_mprintf("INSERT INTO recap_sources VALUES(%lld,%lld,0)", recapJob, second);
  assert(!sqlite3_exec(db,source,NULL,NULL,NULL));
  sqlite3_free(source);
  sqlite3_close(db);
  NSString *configPath = @(config);

  AscoltoCallDetail *detail = load_version(configPath, call, 0);
  assert(detail.versions.count == 3);
  assert(detail.versions[0].original && detail.versions[0].sessionID == call);
  assert(detail.versions[1].sessionID == first && detail.versions[2].sessionID == second);
  assert([detail.versions[2].modelID isEqual:@"fixture-model"]);
  assert(detail.shownSessionID == second && detail.turns.count == 1);
  assert(!detail.recapStale && [detail.readableArtifacts[@"transcript_md"] isEqual:files[@(second)]]);
  assert([detail.turns[0].text isEqual:@"Seconda versione"]);
  assert([detail.speakerLabels isEqual:@[@"SPEAKER_1"]]);
  assert([detail.transcriptionModelID isEqual:@"fixture-model"]);
  detail = load_version(configPath, call, call);
  assert(detail.shownSessionID == call && [detail.turns[0].text isEqual:@"Testo originale"]);
  assert(detail.recapStale && [detail.readableArtifacts[@"transcript_md"] isEqual:files[@(call)]]);
  detail = load_version(configPath, call, first);
  assert(detail.shownSessionID == first && [detail.turns[0].text isEqual:@"Prima versione"]);
  detail = load_version(configPath, call, running);
  assert(detail.shownSessionID == second);
  detail = load_version(configPath, plain, 0);
  assert(detail.versions.count == 0 && detail.shownSessionID == plain);
  assert([detail.turns[0].text isEqual:@"Solo originale"]);

  AscoltoCallsViewController *calls = [AscoltoCallsViewController new];
  calls.snapshot = ^NSDictionary * { return @{@"configPath": configPath}; };
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1080, 720)
      styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
  window.contentViewController = calls;
  [calls reload];
  pump_run_loop(0.4);
  open_detail_card(calls, call);
  pump_run_loop(0.4);
  NSView *container = [calls valueForKey:@"detailContainer"];
  click_tab(container, @"detailTabTranscript");
  pump_run_loop(0.2);
  NSPopUpButton *menu = (NSPopUpButton *)view_with_identifier(container, @"transcriptVersion");
  assert([menu isKindOfClass:NSPopUpButton.class] && menu.numberOfItems == 3);
  assert([menu.selectedItem.representedObject longLongValue] == second);
  assert([menu.itemArray[0].title hasPrefix:@"Prima trascrizione"]);
  assert(view_has_text(container, @"Seconda versione") && !view_has_text(container, @"Testo originale"));
  {
    NSView *content = window.contentView;
    [content layoutSubtreeIfNeeded];
    NSBitmapImageRep *bitmap = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
    [content cacheDisplayInRect:content.bounds toBitmapImageRep:bitmap];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [[NSFileManager defaultManager] createDirectoryAtPath:@"build/history-previews"
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    assert([png writeToFile:@"build/history-previews/call-detail-transcript-versions.png" atomically:YES]);
  }
  [menu selectItemAtIndex:0];
  [NSApp sendAction:menu.action to:menu.target from:menu];
  pump_run_loop(0.4);
  assert(view_has_text(container, @"Testo originale") && !view_has_text(container, @"Seconda versione"));
  menu = (NSPopUpButton *)view_with_identifier(container, @"transcriptVersion");
  assert([menu.selectedItem.representedObject longLongValue] == call);

  /* Another call has no menu, and coming back opens on the newest again. */
  [calls openSession:plain];
  pump_run_loop(0.4);
  click_tab(container, @"detailTabTranscript");
  pump_run_loop(0.2);
  assert(!view_with_identifier(container, @"transcriptVersion"));
  [calls openSession:call];
  pump_run_loop(0.4);
  click_tab(container, @"detailTabTranscript");
  pump_run_loop(0.2);
  assert(view_has_text(container, @"Seconda versione"));
  ((void (*)(id, SEL, NSInteger, NSPoint))objc_msgSend)(calls, NSSelectorFromString(@"beginEditingTurnAtIndex:atPoint:"), 0, NSZeroPoint);
  NSTextView *editor = [calls valueForKey:@"turnEditor"];
  assert(editor && [editor.string isEqual:@"Seconda versione"]);
  editor.string = @"Edited version";
  menu = (NSPopUpButton *)view_with_identifier(container, @"transcriptVersion");
  [menu selectItemAtIndex:0];
  [NSApp sendAction:menu.action to:menu.target from:menu];
  wait_for(^BOOL { return view_has_text(container, @"Testo originale") && ![calls valueForKey:@"turnEditor"]; });
  AscoltoCallDetail *edited = load_version(configPath, call, second);
  assert(edited.recapStale && edited.correctionCount == 1 && [edited.turns[0].text isEqual:@"Edited version"]);
  assert(load_version(configPath, call, call).correctionCount == 0);
  db = open_database(directory);
  char *history = sqlite3_mprintf("SELECT count(*) FROM utterance_edits WHERE session_id=%lld", call);
  assert(scalar(db,history) == 0);
  sqlite3_free(history);
  history = sqlite3_mprintf("SELECT count(*) FROM utterance_edits WHERE session_id=%lld AND author='user'"
      " AND before_value='Seconda versione' AND after_value='Edited version'", second);
  assert(scalar(db,history) == 1);
  sqlite3_free(history);
  sqlite3_close(db);
  assert([[NSString stringWithContentsOfFile:files[@(second)] encoding:NSUTF8StringEncoding error:NULL] containsString:@"Edited version"]);
  assert([[NSString stringWithContentsOfFile:files[@(call)] encoding:NSUTF8StringEncoding error:NULL] isEqual:@"Testo originale"]);
  __block NSString *opened = nil;
  calls.openPath = ^(NSString *path) { opened = path; };
  for (NSNumber *session in @[@(call), @(second)]) {
    menu = (NSPopUpButton *)view_with_identifier(container, @"transcriptVersion");
    [menu selectItemAtIndex:session.longLongValue == call ? 0 : 2];
    [NSApp sendAction:menu.action to:menu.target from:menu];
    wait_for(^BOOL { return ((AscoltoCallDetail *)[calls valueForKey:@"detail"]).shownSessionID == session.longLongValue; });
    [(NSButton *)view_with_identifier(container, @"detailFile") performClick:nil];
    assert([opened isEqual:files[session]]);
  }
  NSOperationQueue *queue = [calls valueForKey:@"providerQueue"];
  queue.suspended = YES;
  click_tab(container, @"detailTabSummary");
  assert(view_with_identifier(container, @"recapStale"));
  [(NSButton *)view_with_identifier(container, @"regenerateSummary") performClick:nil];
  assert(queue.operationCount == 1);
  NSData *payload = [queue.operations.firstObject valueForKey:@"request"];
  NSDictionary *request = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
  assert([request[@"session_id"] longLongValue] == call && [request[@"source_session_id"] longLongValue] == second);
  [queue cancelAllOperations];
  queue.suspended = NO;
  db = open_database(directory);
  assert(!sqlite3_exec(db, "UPDATE recap_sources SET edit_revision=(SELECT max(id) FROM utterance_edits WHERE session_id=recap_sources.source_session_id)", NULL,NULL,NULL));
  sqlite3_close(db);
  assert(!load_version(configPath, call, second).recapStale && load_version(configPath, call, call).recapStale);
  window.contentViewController = nil;
}

/* The Details card lists each saved file as a link that opens it. */
static void test_detail_file_links(void) {
  [NSApplication sharedApplication];
  char directory[] = "/tmp/ascolto-file-links-XXXXXX";
  assert(mkdtemp(directory));
  char config[600];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  ascolto_db_t *store = NULL;
  assert(!ascolto_storage_open(config, &store));
  ascolto_db_close(store);
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"linked-call"];
  assert([NSFileManager.defaultManager createDirectoryAtPath:folder
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *recap = [folder stringByAppendingPathComponent:@"recap.md"];
  write_text(transcript.fileSystemRepresentation, "# Linked\n");
  write_text(recap.fileSystemRepresentation, "# Recap\n");
  sqlite3 *db = open_database(directory);
  int64_t now = ascolto_db_now_ms();
  int64_t call = insert_session(db, "Linked call", now - 3600000, now - 60000, NULL);
  insert_utterance(db, call, insert_speaker(db, call, "SPEAKER_1"), 0, 1000, "Testo");
  insert_artifact(db, call, "transcript_md", transcript.fileSystemRepresentation, "ready");
  insert_artifact(db, call, "recap_md", recap.fileSystemRepresentation, "ready");
  sqlite3_close(db);

  AscoltoCallsViewController *calls = [AscoltoCallsViewController new];
  NSString *configPath = @(config);
  calls.snapshot = ^NSDictionary * { return @{@"configPath": configPath}; };
  __block NSString *opened = nil;
  calls.openPath = ^(NSString *path) { opened = path; };
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1080, 720)
      styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
  window.contentViewController = calls;
  [calls reload];
  pump_run_loop(0.4);
  [calls openSession:call];
  pump_run_loop(0.4);
  NSView *container = [calls valueForKey:@"detailContainer"];
  NSMutableArray<NSView *> *links = [NSMutableArray array];
  collect_views_with_identifier(container, @"detailFile", links);
  assert(links.count == 2);
  NSButton *first = (NSButton *)links[0];
  NSButton *second = (NSButton *)links[1];
  assert([first isKindOfClass:NSButton.class] && [second isKindOfClass:NSButton.class]);
  assert([first.title isEqual:@"transcript.md"] && [first.toolTip isEqual:transcript]);
  assert([second.title isEqual:@"recap.md"] && [second.toolTip isEqual:recap]);
  [second performClick:nil];
  assert([opened isEqual:recap]);
  [first performClick:nil];
  assert([opened isEqual:transcript]);
  window.contentViewController = nil;
  printf("Detail file links passed\n");
}

static void write_png(NSString *path, NSColor *colour) {
  NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:320 pixelsHigh:200
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace
      bytesPerRow:0 bitsPerPixel:0];
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
  [colour setFill];
  NSRectFill(NSMakeRect(0, 0, 320, 200));
  [NSGraphicsContext restoreGraphicsState];
  assert([[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES]);
}

static void save_preview(NSWindow *window, NSString *name) {
  NSView *content = window.contentView;
  [content layoutSubtreeIfNeeded];
  NSBitmapImageRep *bitmap = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
  [content cacheDisplayInRect:content.bounds toBitmapImageRep:bitmap];
  NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  [NSFileManager.defaultManager createDirectoryAtPath:@"build/history-previews" withIntermediateDirectories:YES
                                           attributes:nil error:NULL];
  assert([png writeToFile:[@"build/history-previews" stringByAppendingPathComponent:name] atomically:YES]);
}

static int64_t db_value(const char *directory, NSString *query) {
  sqlite3 *db = open_database(directory);
  sqlite3_busy_timeout(db, 2000);
  int64_t value = scalar(db, query.UTF8String);
  sqlite3_close(db);
  return value;
}

static void wait_for(BOOL (^condition)(void)) {
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!condition() && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  assert(condition());
}

@interface FixtureNotificationCenter : NSObject
@property BOOL granted;
@property BOOL failScheduling;
@property NSInteger requested;
@property NSInteger scheduled;
@property NSURL *staged;
@end

@implementation FixtureNotificationCenter
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options completionHandler:(void (^)(BOOL, NSError *))done {
  assert(options & UNAuthorizationOptionAlert);
  self.requested++;
  done(self.granted, nil);
}
- (void)addNotificationRequest:(UNNotificationRequest *)request withCompletionHandler:(void (^)(NSError *))done {
  self.scheduled++;
  self.staged = request.content.attachments.firstObject.URL;
  assert(self.staged && [NSFileManager.defaultManager isReadableFileAtPath:self.staged.path]);
  done(self.failScheduling ? [NSError errorWithDomain:@"fixture" code:1 userInfo:nil] : nil);
}
@end

static void test_notification_attachment_lifetime(void) {
  NSString *basename = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"png"];
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:basename];
  write_png(path, NSColor.systemTealColor);
  NSFileManager *files = NSFileManager.defaultManager;
  FixtureNotificationCenter *center = [FixtureNotificationCenter new];
  AscoltoPostImageNotification((id)center, 1, 2, @"Image call", @"clipboard", path, nil);
  assert(center.requested == 1 && center.scheduled == 0);
  for (NSString *entry in [files contentsOfDirectoryAtPath:NSTemporaryDirectory() error:NULL]) {
    NSString *extra = [[NSTemporaryDirectory() stringByAppendingPathComponent:entry] stringByAppendingPathComponent:basename];
    assert(![files fileExistsAtPath:extra]);
  }
  center.granted = YES;
  for (NSNumber *failed in @[@YES, @NO]) {
    center.failScheduling = failed.boolValue;
    AscoltoPostImageNotification((id)center, 1, 2, @"Image call", @"clipboard", path, nil);
    assert(![center.staged.path isEqual:path]);
    assert(![files fileExistsAtPath:center.staged.URLByDeletingLastPathComponent.path]);
    assert([files isReadableFileAtPath:path]);
  }
  assert(center.scheduled == 2 && [files removeItemAtPath:path error:NULL]);
}

/* A fake image source the capture drives like Spotlight or the clipboard. */
@interface FakeImageSource : NSObject <AscoltoImageSource>
@property (nonatomic, assign) BOOL running;
@end
@implementation FakeImageSource
@synthesize found = _found;
- (void)start { self.running = YES; }
- (void)stop { self.running = NO; }
- (void)emit:(NSDate *)date name:(NSString *)name {
  AscoltoCapturedImage *image = [AscoltoCapturedImage new];
  image.path = name;
  image.date = date;
  image.source = @"screenshot";
  if (self.found) self.found(image);
}
@end

/* Automatic capture adds only images made inside the call and outside its
 * pauses, keeps screenshots for the tail after the end, and honours the
 * switches read at call start. */
static void test_image_capture_window(void) {
  AscoltoImageCapture *capture = [[AscoltoImageCapture alloc] initWithConfigPath:@"/nonexistent/config.json"];
  FakeImageSource *shots = [FakeImageSource new];
  FakeImageSource *clips = [FakeImageSource new];
  capture.screenshots = shots;
  capture.clipboard = clips;
  capture.tail = 0.3;
  NSMutableArray<NSString *> *added = [NSMutableArray array];
  NSMutableArray<NSNumber *> *offsets = [NSMutableArray array];
  __block NSInteger notified = 0;
  capture.add = ^(int64_t session, AscoltoCapturedImage *image, int64_t offset, void (^done)(int64_t)) {
    assert(session == 7);
    [added addObject:image.path];
    [offsets addObject:@(offset)];
    done((int64_t)added.count);
  };
  capture.added = ^(int64_t session, int64_t imageID, AscoltoCapturedImage *image, BOOL notify) {
    (void)session; (void)image;
    assert(imageID > 0);
    if (notify) notified++;
  };
  NSDate *start = [NSDate dateWithTimeIntervalSinceNow:-60];
  [capture updateSession:7 started:start paused:NO screenshots:YES clipboard:YES notify:YES];
  assert(shots.running && clips.running);
  [shots emit:[start dateByAddingTimeInterval:-5] name:@"before"];
  [shots emit:[start dateByAddingTimeInterval:30] name:@"inside"];
  [capture updateSession:7 started:start paused:YES screenshots:YES clipboard:YES notify:YES];
  [shots emit:[NSDate date] name:@"paused"];
  pump_run_loop(0.05);
  [capture updateSession:7 started:start paused:NO screenshots:YES clipboard:YES notify:YES];
  [capture updateSession:7 started:start paused:NO screenshots:NO clipboard:NO notify:NO];
  assert(([capture.currentCallOptions isEqual:@{@"imageScreenshots": @YES, @"imageClipboard": @YES, @"imageNotifications": @YES}]));
  [shots emit:[NSDate date] name:@"mid-call-screenshot"];
  [clips emit:[NSDate date] name:@"after-pause"];
  [capture updateSession:0 started:nil paused:NO screenshots:YES clipboard:YES notify:YES];
  /* The clipboard stops with the call, screenshots wait for the tail. */
  assert(shots.running && !clips.running);
  [shots emit:[NSDate dateWithTimeIntervalSinceNow:-0.5] name:@"late-indexed"];
  [shots emit:[NSDate dateWithTimeIntervalSinceNow:5] name:@"after-end"];
  pump_run_loop(0.5);
  assert(!shots.running);
  assert(([added isEqual:@[@"inside", @"mid-call-screenshot", @"after-pause", @"late-indexed"]]));
  assert(llabs(offsets[0].longLongValue - 30000) < 5);
  assert(notified == 4 && !capture.currentCallOptions);
  /* Switches off: nothing runs, and notifications follow their own switch. */
  [capture updateSession:8 started:[NSDate date] paused:NO screenshots:NO clipboard:NO notify:NO];
  assert(!shots.running && !clips.running);
  [capture updateSession:0 started:nil paused:NO screenshots:NO clipboard:NO notify:NO];
  printf("Image capture: only images inside the call and outside pauses, a tail for late screenshots, switches read at start PASS\n");
}

/* Images join the transcript between turns, open in Quick Look, are removed
 * after a confirmation, dropped from the Finder, pasted and moved; turns are
 * corrected in place, moved to another speaker and restored from history. */
static void test_images_and_corrections(void) {
  [NSApplication sharedApplication];
  char directoryBuffer[] = "/tmp/ascolto-images-ui-XXXXXX";
  assert(mkdtemp(directoryBuffer));
  const char *directory = directoryBuffer;
  char config[600];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  ascolto_db_t *store = NULL;
  assert(!ascolto_storage_open(config, &store));
  ascolto_db_close(store);
  NSString *root = @(directory);
  NSString *folder = [root stringByAppendingPathComponent:@"call"];
  assert([NSFileManager.defaultManager createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Data"]
                                 withIntermediateDirectories:YES attributes:nil error:NULL]);
  NSString *md = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *jsonl = [folder stringByAppendingPathComponent:@"Data/transcript.jsonl"];
  write_text(md.fileSystemRepresentation, "# Call transcript\n");
  write_text(jsonl.fileSystemRepresentation, "{}\n");
  NSString *original = [root stringByAppendingPathComponent:@"Screenshot one.png"];
  write_png(original, NSColor.systemTealColor);
  NSString *later = [root stringByAppendingPathComponent:@"Whiteboard.png"];
  write_png(later, NSColor.systemOrangeColor);
  NSString *movie = [root stringByAppendingPathComponent:@"Clip.mov"];
  write_text(movie.fileSystemRepresentation, "not a movie");

  sqlite3 *db = open_database(directory);
  int64_t now = ascolto_db_now_ms();
  int64_t started = now - 3600000;
  int64_t call = insert_session(db, "Images review", started, started + 600000, NULL);
  set_job(db, call, "completed", 100, 100);
  int64_t one = insert_speaker(db, call, "SPEAKER_1");
  insert_speaker(db, call, "SPEAKER_2");
  insert_utterance(db, call, one, 10000, 15000, "Here is the dashbord");
  insert_utterance(db, call, one, 60000, 65000, "And the second slide");
  insert_artifact(db, call, "transcript_md", md.fileSystemRepresentation, "ready");
  insert_artifact(db, call, "transcript_jsonl", jsonl.fileSystemRepresentation, "ready");
  /* A summary written before any correction. */
  NSString *recap = [folder stringByAppendingPathComponent:@"recap.md"];
  write_text(recap.fileSystemRepresentation, "## Summary\nShort.\n");
  insert_artifact(db, call, "recap_md", recap.fileSystemRepresentation, "ready");
  sqlite3_close(db);
  NSString *configPath = @(config);
  int64_t first = 0;
  assert(!ascolto_storage_image_add(config, call, original.fileSystemRepresentation, 30000, "screenshot", 0, &first));

  AscoltoCallsViewController *calls = [AscoltoCallsViewController new];
  calls.snapshot = ^NSDictionary * { return @{@"configPath": configPath}; };
  __block NSString *previewed = nil;
  calls.previewImageHandler = ^(NSString *path) { previewed = path; };
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1080, 720)
      styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  window.contentViewController = calls;
  [calls reload];
  pump_run_loop(0.4);
  [calls openSession:call];
  pump_run_loop(0.4);
  NSView *container = [calls valueForKey:@"detailContainer"];
  click_tab(container, @"detailTabTranscript");
  pump_run_loop(0.4);

  /* The screenshot sits between the two turns. */
  NSStackView *stack = [calls valueForKey:@"transcriptStack"];
  assert(stack);
  NSMutableArray<NSString *> *order = [NSMutableArray array];
  for (NSView *view in stack.arrangedSubviews)
    if ([view.identifier hasPrefix:@"turnRow:"] || [view.identifier hasPrefix:@"imageRow:"]) [order addObject:view.identifier];
  NSString *imageID = [NSString stringWithFormat:@"imageRow:%lld", (long long)first];
  assert(([order isEqual:@[@"turnRow:0", imageID, @"turnRow:1"]]));
  NSView *imageRow = view_with_identifier(container, imageID);
  pump_run_loop(0.4);
  save_preview(window, @"call-detail-transcript-image.png");
  ((void (*)(id, SEL))objc_msgSend)(imageRow, NSSelectorFromString(@"openImage"));
  assert([previewed hasSuffix:@"Screenshots/Screenshot one.png"]);

  /* Remove asks first; Cancel keeps it, Rimuovi deletes only the copy. */
  NSButton *remove = (NSButton *)view_with_identifier(container, [NSString stringWithFormat:@"imageRemove:%lld", (long long)first]);
  [remove performClick:nil];
  NSView *host = window.contentView;
  assert(view_with_identifier(host, @"imageRemoveConfirmation"));
  save_preview(window, @"call-detail-image-remove.png");
  [(NSButton *)view_with_identifier(host, @"imageRemoveConfirmationCancel") performClick:nil];
  assert(!view_with_identifier(host, @"imageRemoveConfirmation"));
  assert(db_value(directory, @"SELECT count(*) FROM call_images") == 1);
  [(NSButton *)view_with_identifier(container, [NSString stringWithFormat:@"imageRemove:%lld", (long long)first]) performClick:nil];
  [(NSButton *)view_with_identifier(host, @"imageRemoveConfirmationConfirm") performClick:nil];
  wait_for(^BOOL { return db_value(directory, @"SELECT count(*) FROM call_images") == 0; });
  assert([NSFileManager.defaultManager fileExistsAtPath:original]);
  assert(![NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:@"Screenshots/Screenshot one.png"]]);

  /* A Finder drop: an image taken during the call goes to its own time, one
     from outside the call to the drop point, and a video is refused. */
  NSDate *during = [NSDate dateWithTimeIntervalSince1970:(started + 62000) / 1000.0];
  [NSFileManager.defaultManager setAttributes:@{NSFileCreationDate: during} ofItemAtPath:original error:NULL];
  [NSFileManager.defaultManager setAttributes:@{NSFileCreationDate: [NSDate dateWithTimeIntervalSince1970:1000]}
                                 ofItemAtPath:later error:NULL];
  NSArray<NSURL *> *urls = @[[NSURL fileURLWithPath:original], [NSURL fileURLWithPath:later], [NSURL fileURLWithPath:movie]];
  BOOL (*add)(id, SEL, id, int64_t, id) = (BOOL (*)(id, SEL, id, int64_t, id))objc_msgSend;
  assert(add(calls, NSSelectorFromString(@"addImageFiles:dropOffset:source:"), urls, 10000, @"dropped"));
  wait_for(^BOOL { return db_value(directory, @"SELECT count(*) FROM call_images") == 2; });
  pump_run_loop(0.4);
  int64_t whiteboard = db_value(directory, @"SELECT id FROM call_images WHERE path LIKE '%Whiteboard.png'");
  assert(db_value(directory, [NSString stringWithFormat:@"SELECT offset_ms FROM call_images WHERE id=%lld", (long long)whiteboard]) == 10000);
  int64_t dropped = db_value(directory, @"SELECT offset_ms FROM call_images WHERE path LIKE '%Screenshot one%'");
  /* Spotlight may not have indexed the fixture: its file date still counts. */
  assert(dropped == 62000);
  assert(view_has_text(container, @"Video e altri file non si possono aggiungere, solo immagini."));

  /* Moving an image puts it before the turn it was dropped on. */
  ((void (*)(id, SEL, int64_t, int64_t))objc_msgSend)(calls, NSSelectorFromString(@"moveImage:to:"), whiteboard, 60000);
  wait_for(^BOOL { return db_value(directory, [NSString stringWithFormat:@"SELECT offset_ms FROM call_images WHERE id=%lld", (long long)whiteboard]) == 60000; });
  pump_run_loop(0.4);
  stack = [calls valueForKey:@"transcriptStack"];
  NSView *secondTurn = view_with_identifier(stack, @"turnRow:1");
  ((void (*)(id, SEL, id))objc_msgSend)(calls, NSSelectorFromString(@"showDropPlaceholderBefore:"), secondTurn);
  assert(view_with_identifier(stack, @"imageDropPlaceholder"));
  save_preview(window, @"call-detail-image-drop-placeholder.png");
  ((void (*)(id, SEL))objc_msgSend)(calls, NSSelectorFromString(@"endTranscriptDrop"));
  assert(!view_with_identifier(stack, @"imageDropPlaceholder"));

  /* ⌘V pastes the clipboard image; with no copy time and no player it goes
     to the start. */
  NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
  [pasteboard clearContents];
  [pasteboard setData:[NSData dataWithContentsOfFile:later] forType:NSPasteboardTypePNG];
  assert([calls pasteImageFromPasteboard:pasteboard]);
  wait_for(^BOOL { return db_value(directory, @"SELECT count(*) FROM call_images WHERE source='pasted'") == 1; });
  [pasteboard releaseGlobally];
  NSString *markdown = [NSString stringWithContentsOfFile:md encoding:NSUTF8StringEncoding error:NULL];
  assert([markdown containsString:@"](<Screenshots/Whiteboard.png>)"]);

  /* Correcting a turn: double-click opens the editor, Return saves. */
  pump_run_loop(0.4);
  ((void (*)(id, SEL, NSInteger, NSPoint))objc_msgSend)(calls, NSSelectorFromString(@"beginEditingTurnAtIndex:atPoint:"), 0, NSZeroPoint);
  NSTextView *editor = [calls valueForKey:@"turnEditor"];
  assert(editor && [editor.string isEqual:@"Here is the dashbord"]);
  save_preview(window, @"call-detail-turn-editing.png");
  editor.string = @"Here is the dashboard";
  [editor doCommandBySelector:@selector(insertNewline:)];
  assert(![calls valueForKey:@"turnEditor"]);
  wait_for(^BOOL { return db_value(directory, @"SELECT count(*) FROM utterances WHERE text='Here is the dashboard'") == 1; });
  pump_run_loop(0.5);
  assert(view_with_identifier(container, @"turnCorrected:0"));
  NSTextField *mark = (NSTextField *)view_with_identifier(container, @"turnCorrected:0");
  assert([mark.stringValue isEqual:@"corretto"] && [mark.toolTip hasPrefix:@"Ultima modifica: Tu"]);
  save_preview(window, @"call-detail-turn-corrected.png");
  /* Escape leaves the archive alone. */
  ((void (*)(id, SEL, NSInteger, NSPoint))objc_msgSend)(calls, NSSelectorFromString(@"beginEditingTurnAtIndex:atPoint:"), 1, NSZeroPoint);
  editor = [calls valueForKey:@"turnEditor"];
  editor.string = @"Discarded";
  [editor doCommandBySelector:@selector(cancelOperation:)];
  pump_run_loop(0.3);
  assert(db_value(directory, @"SELECT count(*) FROM utterances WHERE text='Discarded'") == 0);

  /* The context menu offers Correggi, Sposta a parlante, Cronologia and
     Ripristina originale; a new speaker separates the turn. */
  NSView *row = view_with_identifier(container, @"turnRow:0");
  NSMenu *menu = [row menuForEvent:[NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSZeroPoint
      modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1]];
  NSArray *titles = [menu.itemArray valueForKey:@"title"];
  assert([titles containsObject:@"Correggi"] && [titles containsObject:@"Sposta a parlante"] &&
         [titles containsObject:@"Cronologia…"] && [titles containsObject:@"Ripristina originale"]);
  NSMenu *speakers = [menu itemWithTitle:@"Sposta a parlante"].submenu;
  assert([speakers itemWithTitle:@"Parlante 2"] && [speakers itemWithTitle:@"Nuovo parlante"]);
  NSMenuItem *fresh = [speakers itemWithTitle:@"Nuovo parlante"];
  [NSApp sendAction:fresh.action to:fresh.target from:fresh];
  wait_for(^BOOL { return db_value(directory, [NSString stringWithFormat:@"SELECT count(*) FROM speakers WHERE session_id=%lld", (long long)call]) == 3; });
  assert(db_value(directory, @"SELECT count(*) FROM utterance_edits WHERE field='speaker' AND after_value='SPEAKER_3'") == 1);

  /* History lists the model's text first; Ripristina originale restores text
     and speaker as new steps. */
  __block NSArray<AscoltoTurnEdit *> *history = nil;
  int64_t turn = db_value(directory, @"SELECT id FROM utterances WHERE start_ms=10000");
  AscoltoLoadTurnHistory(configPath, turn, @"whistle", ^(NSArray<AscoltoTurnEdit *> *edits) { history = edits; });
  wait_for(^BOOL { return history != nil; });
  assert(history.count == 4 && [history[0].value isEqual:@"Here is the dashbord"] && [history[0].author isEqual:@"whistle"]);
  pump_run_loop(0.4);
  row = view_with_identifier(container, @"turnRow:0");
  menu = [row menuForEvent:[NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSZeroPoint
      modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1]];
  NSMenuItem *restore = [menu itemWithTitle:@"Ripristina originale"];
  [NSApp sendAction:restore.action to:restore.target from:restore];
  wait_for(^BOOL { return db_value(directory, @"SELECT count(*) FROM utterance_edits") == 4; });
  assert(db_value(directory, @"SELECT count(*) FROM utterances WHERE text='Here is the dashbord'") == 1);

  /* The summary says it predates the corrections. */
  click_tab(container, @"detailTabSummary");
  pump_run_loop(0.3);
  assert(view_with_identifier(container, @"recapStale"));

  /* A thumbnail keeps the picture's proportions: 320×200 at 240 wide. */
  click_tab(container, @"detailTabTranscript");
  pump_run_loop(0.5);
  NSImageView *thumb = (NSImageView *)view_with_identifier(container,
      [NSString stringWithFormat:@"imageThumbnail:%lld", (long long)whiteboard]);
  [container layoutSubtreeIfNeeded];
  assert(thumb && fabs(NSHeight(thumb.frame) - 150) < 0.5 && fabs(NSWidth(thumb.frame) - 240) < 0.5);

  /* The speaker editor opened from a turn moves only that turn. */
  [(NSButton *)view_with_identifier(container, @"turnSpeaker:SPEAKER_1") performClick:nil];
  pump_run_loop(0.2);
  assert(view_with_identifier(container, @"speakerMoveRow"));
  NSButton *toTwo = (NSButton *)view_with_identifier(container, @"turnMove:SPEAKER_2");
  assert(toTwo && view_with_identifier(container, @"turnMove:"));
  save_preview(window, @"call-detail-speaker-move.png");
  [toTwo performClick:nil];
  wait_for(^BOOL { return db_value(directory, @"SELECT count(*) FROM utterances u JOIN speakers s ON s.id=u.speaker_id WHERE u.start_ms=10000 AND s.label='SPEAKER_2'") == 1; });
  pump_run_loop(0.5);
  assert(view_with_identifier(container, @"turnCorrected:0"));

  /* Cronologia lists the steps with Ripristina. */
  NSMenuItem *historyItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
  historyItem.tag = 0;
  ((void (*)(id, SEL, id))objc_msgSend)(calls, NSSelectorFromString(@"showTurnHistory:"), historyItem);
  wait_for(^BOOL { return [calls valueForKey:@"historyPopover"] != nil; });
  NSPopover *popover = [calls valueForKey:@"historyPopover"];
  NSView *historyView = popover.contentViewController.view;
  historyView.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  NSButton *firstRestore = (NSButton *)view_with_identifier(historyView, @"historyRestore:0");
  assert([firstRestore.title isEqual:@"Ripristina"]);
  assert(view_with_identifier(historyView, @"historyRestore:0"));
  [historyView layoutSubtreeIfNeeded];
  if (NSIsEmptyRect(historyView.bounds)) [historyView setFrameSize:historyView.fittingSize];
  [historyView layoutSubtreeIfNeeded];
  {
    NSBitmapImageRep *bitmap = [historyView bitmapImageRepForCachingDisplayInRect:historyView.bounds];
    [historyView cacheDisplayInRect:historyView.bounds toBitmapImageRep:bitmap];
    assert([[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:@"build/history-previews/call-detail-turn-history.png" atomically:YES]);
  }
  [popover close];

  /* Retranscribing says the corrections stay in this version. */
  [calls presentRetranscriptionForSession:call language:@"it" window:window completion:nil];
  pump_run_loop(0.3);
  NSPanel *sheet = [calls valueForKey:@"retranscriptionSheet"];
  assert(sheet);
  NSTextField *sheetBody = (NSTextField *)view_with_identifier(sheet.contentView, @"retranscribeBody");
  assert(sheetBody && [sheetBody.stringValue containsString:@"La tua correzione resta nella versione attuale"]);
  {
    NSView *content = sheet.contentView;
    NSBitmapImageRep *bitmap = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
    [content cacheDisplayInRect:content.bounds toBitmapImageRep:bitmap];
    assert([[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:@"build/history-previews/call-detail-retranscribe-corrections.png" atomically:YES]);
  }
  [(NSButton *)view_with_identifier(sheet.contentView, @"retranscribeCancel") performClick:nil];
  pump_run_loop(0.3);
  assert([calls valueForKey:@"retranscriptionSheet"] == nil);

  /* A notification click opens the call on its Transcript, at the image. */
  click_tab(container, @"detailTabSummary");
  [calls performSelector:@selector(back:) withObject:nil];
  search_calls(calls, @"No matching image call");
  assert(!detail_card_for(calls, call));
  [calls openSession:call revealImage:whiteboard];
  wait_for(^BOOL { return [[calls valueForKey:@"detailTab"] integerValue] == 1; });
  pump_run_loop(0.3);
  NSScrollView *scroll = [calls valueForKey:@"transcriptScroll"];
  NSView *revealed = view_with_identifier(container, [NSString stringWithFormat:@"imageRow:%lld", (long long)whiteboard]);
  assert(scroll && revealed);
  NSRect visible = [revealed convertRect:revealed.bounds toView:scroll.documentView];
  assert(NSIntersectsRect(visible, scroll.contentView.bounds));

  /* During the call the live transcript shows the images too. */
  calls.snapshot = ^NSDictionary * {
    return @{@"configPath": configPath, @"recordingSessionID": @(call), @"state": @(ASCOLTO_STATE_RECORDING)};
  };
  [calls reload];
  pump_run_loop(0.4);
  [calls openSession:call];
  pump_run_loop(0.5);
  assert([[calls valueForKey:@"detailTab"] integerValue] == 1);
  assert(view_with_identifier(container, @"liveTranscriptNote"));
  assert(view_with_identifier(container, [NSString stringWithFormat:@"imageRow:%lld", (long long)whiteboard]));
  assert(!view_with_identifier(container, @"turnCorrected:0"));
  window.contentViewController = nil;
  printf("Images and corrections: thumbnails between turns, Quick Look, confirmed removal, Finder drop by time, move, paste, in-place correction, speaker move, history restore and stale summary, proportional thumbnails, single-turn speaker move, history popover, retranscription notice, reveal from a notification and live images PASS; build/history-previews/call-detail-{transcript-image,image-remove,image-drop-placeholder,turn-editing,turn-corrected,speaker-move,turn-history,retranscribe-corrections}.png written\n");
}

static void write_detail_preview(AscoltoSettingsWindow *mainWindow, NSWindow *window,
                                 NSString *name, NSString *previews) {
  [mainWindow layoutSharedWindow];
  [window.contentView layoutSubtreeIfNeeded];
  [[(NSViewController *)[mainWindow valueForKey:@"calls"] view] layoutSubtreeIfNeeded];
  [window displayIfNeeded];
  NSData *png = shared_window_png(mainWindow);
  assert(png.length > 0);
  NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:png];
  assert(bitmap.pixelsWide == 1080 && bitmap.pixelsHigh == 720);
  NSColor *background = [[bitmap colorAtX:700 y:710] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
  assert(background.redComponent > 0.9 && background.greenComponent > 0.9 &&
         background.blueComponent > 0.85);
  assert([png writeToFile:[previews stringByAppendingPathComponent:name] atomically:YES]);
}

static NSInteger action_button_count(NSView *view);

/* Ticket 03: while a call runs, the card is the first of the list, keeps the
 * elapsed time, pauses at once, confirms the stop and survives a search. When
 * the session ends, the call returns to the archive list as a normal row. */
/* ASCOLTO_HISTORY_ONLY=name[,name] runs only those verifications while one
 * area is being worked on; the full suite still runs before a commit. */
static BOOL history_check_enabled(const char *name) {
  const char *only = getenv("ASCOLTO_HISTORY_ONLY");
  if (!only || !only[0]) return YES;
  NSArray<NSString *> *names = [@(only) componentsSeparatedByString:@","];
  return [names containsObject:@(name)];
}

static void verify_recording_card(AscoltoSettingsWindow *mainWindow,
                                  AscoltoCallsViewController *calls,
                                  NSString *previews, ascolto_live_app_t *app,
                                  int64_t session) {
  NSWindow *window = mainWindow.window;
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  /* Permission substitute for the reference screen: nothing is missing, so
   * the setup banner leaves the card on the design's list. */
  app->microphone_permission = ASCOLTO_PERMISSION_GRANTED;
  app->audio_capture_permission = ASCOLTO_PERMISSION_GRANTED;
  app->state = ASCOLTO_STATE_RECORDING;
  app->files.database_session = session;
  snprintf(app->call_meta.calendar_title, sizeof(app->call_meta.calendar_title), "Design review");
  app->session_start_epoch_s = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 754.0;
  ascolto_live_app_publish_snapshot(app);
  [mainWindow refreshNativeValues];

  /* The list follows the copied snapshot on its own timer, without a reload. */
  pump_run_loop(1.6);
  NSView *card = [calls valueForKey:@"recordingCard"];
  assert(card && [card.identifier isEqual:@"recordingCard"]);
  NSArray<NSView*> *entries = list_entries(calls);
  NSUInteger today = [entries indexOfObjectPassingTest:^BOOL(NSView *view, NSUInteger index, BOOL *stop) {
    (void)index; (void)stop;
    return [view.identifier isEqual:@"group:today"];
  }];
  assert(today != NSNotFound && [entries indexOfObject:card] == today + 1);
  assert(view_contains_text(card, @"Design review"));
  assert(view_contains_text(card, @"In registrazione · 12:"));
  /* One call, one card: the archive row waits until the session ends. */
  assert(!detail_card_for(calls, session));
  NSButton *pause = (NSButton *)view_with_identifier(card, @"recordingPause");
  assert_round(pause);
  assert_round(view_with_identifier(card, @"recordingStop"));
  NSButton *stop = (NSButton *)view_with_identifier(card, @"recordingStop");
  assert(pause && pause.toolTip.length && pause.accessibilityLabel.length);
  assert(stop && stop.toolTip.length && stop.accessibilityLabel.length);

  /* Pin the design's minute, then draw the real screen for the comparison. */
  clock_gettime(CLOCK_MONOTONIC, &now);
  app->session_start_epoch_s = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 754.0;
  ascolto_live_app_publish_snapshot(app);
  [calls refreshRecordingCard];
  NSTextField *status = (NSTextField *)view_with_identifier(card, @"recordingStatus");
  assert(status && [status.stringValue isEqual:@"In registrazione · 12:34"]);
  write_detail_preview(mainWindow, window, @"recording-card.png", previews);

  /* Like every card, a click opens the call being recorded; pause and stop
   * keep their own clicks. Back returns to the list with the card. */
  NSClickGestureRecognizer *openCard = (NSClickGestureRecognizer *)card.gestureRecognizers.firstObject;
  assert(openCard && openCard.delegate);
  NSPoint pausePoint = [pause convertPoint:NSMakePoint(NSMidX(pause.bounds), NSMidY(pause.bounds)) toView:nil];
  NSPoint titlePoint = [view_with_identifier(card, @"recordingTitle") convertPoint:NSMakePoint(4, 4) toView:nil];
  NSEvent *(^downAt)(NSPoint) = ^NSEvent *(NSPoint point) {
    return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:point modifierFlags:0
                             timestamp:0 windowNumber:window.windowNumber context:nil
                           eventNumber:0 clickCount:1 pressure:1];
  };
  assert(![openCard.delegate gestureRecognizer:openCard shouldAttemptToRecognizeWithEvent:downAt(pausePoint)]);
  assert([openCard.delegate gestureRecognizer:openCard shouldAttemptToRecognizeWithEvent:downAt(titlePoint)]);
  [NSApp sendAction:openCard.action to:openCard.target from:openCard];
  pump_run_loop(0.6);
  assert([[calls valueForKey:@"selected"] sessionID] == session);
  NSView *recordingDetail = [calls valueForKey:@"detailContainer"];
  assert(!view_with_identifier(recordingDetail, @"detailDelete"));
  /* The recording call opens on its Transcript tab, which shows the live note
   * until someone speaks: no committed turns and no audio or cloud controls. */
  assert([[calls valueForKey:@"detailTab"] integerValue] == 1);
  assert(view_has_text(recordingDetail, @"La trascrizione live appare qui mentre le persone parlano."));
  NSView *liveTab = view_with_identifier(recordingDetail, @"transcriptTab");
  assert(liveTab && !view_with_identifier(recordingDetail, @"audioBar"));
  assert(action_button_count(liveTab) == 0);
  NSButton *detailPause = (NSButton *)view_with_identifier(recordingDetail, @"detailPause");
  NSButton *detailStop = (NSButton *)view_with_identifier(recordingDetail, @"detailStop");
  assert(detailPause && detailStop);
  assert_round(detailPause);
  assert_round(detailStop);
  assert([detailPause.accessibilityLabel isEqual:@"Pausa"] && [detailPause.toolTip isEqual:@"Pausa"]);
  assert([detailPause.image.accessibilityDescription isEqual:@"pause.fill"]);
  assert([detailStop.accessibilityLabel isEqual:@"Termina"] && [detailStop.toolTip isEqual:@"Termina"]);

  /* The live text reaches this tab through the copied snapshot and refreshes
   * on the controller's own timer, not only when the call ends. */
  append_live_turn(app, 0);
  append_live_turn(app, 1);
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  assert(!view_with_identifier(recordingDetail, @"liveTranscriptNote"));
  assert(view_has_text(recordingDetail, @"English sentence 0 about the rollback."));
  assert(view_has_text(recordingDetail, @"Frase italiana 0 sul rollback."));
  assert(view_has_text(recordingDetail, @"English sentence 1 about the rollback."));
  append_draft_live_turn(app, 2);
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  assert(view_has_text(recordingDetail, @"English sentence 2 about the rollback."));
  write_detail_preview(mainWindow, window, @"recording-card-live.png", previews);

  /* Pause acts from the header too, on the same session as the card, and turns
   * into Continue with the play symbol while the state is paused. */
  __block NSInteger detailPauses = 0;
  void (^savedDetailPause)(void) = calls.togglePause;
  calls.togglePause = ^{ detailPauses++; };
  [detailPause performClick:nil];
  assert(detailPauses == 1);
  app->session_paused = true;
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  assert([detailPause.accessibilityLabel isEqual:@"Continua"] && [detailPause.toolTip isEqual:@"Continua"]);
  assert([detailPause.image.accessibilityDescription isEqual:@"play.fill"]);
  [detailPause performClick:nil];
  assert(detailPauses == 2);
  app->session_paused = false;
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  assert([detailPause.accessibilityLabel isEqual:@"Pausa"]);
  assert([detailPause.image.accessibilityDescription isEqual:@"pause.fill"]);
  calls.togglePause = savedDetailPause;

  /* While the call saves, both header actions wait instead of acting, and the
   * header is updated in place rather than rebuilt. */
  app->state = ASCOLTO_STATE_STOPPING;
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  assert(!detailPause.enabled && !detailStop.enabled);
  app->state = ASCOLTO_STATE_RECORDING;
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  assert(detailPause.enabled && detailStop.enabled);

  /* The header's stop is the card's: first click confirms, both say Termina?,
   * and only the second click ends the call. */
  __block NSInteger detailStops = 0;
  void (^savedDetailStop)(void) = calls.stopRecording;
  calls.stopRecording = ^{ detailStops++; };
  [detailStop performClick:nil];
  assert(detailStops == 0);
  assert([[detailStop attributedTitle].string containsString:@"Termina?"]);
  assert([detailStop.accessibilityLabel isEqual:@"Termina?"]);
  [calls performSelector:@selector(back:) withObject:nil];
  pump_run_loop(0.6);
  card = [calls valueForKey:@"recordingCard"];
  NSButton *cardStop = (NSButton *)view_with_identifier(card, @"recordingStop");
  assert(cardStop && [[cardStop attributedTitle].string containsString:@"Termina?"]);
  [cardStop performClick:nil];
  assert(detailStops == 1);
  calls.stopRecording = savedDetailStop;
  pump_run_loop(0.6);
  card = [calls valueForKey:@"recordingCard"];
  assert(card);

  /* Search never hides the running call. */
  search_calls(calls, @"Standup");
  card = [calls valueForKey:@"recordingCard"];
  assert(card && view_contains_text(card, @"In registrazione ·"));
  search_calls(calls, @"nessuna call con questo testo");
  card = [calls valueForKey:@"recordingCard"];
  assert(card && view_contains_text(card, @"Design review"));
  search_calls(calls, @"");

  /* Pause acts on the first click and turns into resume. */
  __block NSInteger pauses = 0;
  void (^savedPause)(void) = calls.togglePause;
  calls.togglePause = ^{ pauses++; };
  pause = (NSButton *)view_with_identifier(card, @"recordingPause");
  [pause performClick:nil];
  assert(pauses == 1);
  app->session_paused = true;
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  card = [calls valueForKey:@"recordingCard"];
  assert(card);
  pause = (NSButton *)view_with_identifier(card, @"recordingPause");
  assert([pause.accessibilityLabel isEqual:@"Continua"] && [pause.toolTip isEqual:@"Continua"]);
  assert(view_contains_text(card, @"In pausa ·"));
  write_detail_preview(mainWindow, window, @"recording-card-paused.png", previews);
  [pause performClick:nil];
  assert(pauses == 2);
  app->session_paused = false;
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(1.2);
  card = [calls valueForKey:@"recordingCard"];
  assert(card && view_contains_text(card, @"In registrazione ·"));

  /* Stop asks first and only the second click ends the call. */
  __block NSInteger stops = 0;
  void (^savedStop)(void) = calls.stopRecording;
  calls.stopRecording = ^{ stops++; };
  stop = (NSButton *)view_with_identifier(card, @"recordingStop");
  [stop performClick:nil];
  assert(stops == 0);
  assert([[stop attributedTitle].string containsString:@"Termina?"]);
  assert([stop.accessibilityLabel containsString:@"Termina?"]);
  [calls.view layoutSubtreeIfNeeded];
  write_detail_preview(mainWindow, window, @"recording-card-stop.png", previews);
  [stop performClick:nil];
  assert(stops == 1);
  assert([[stop attributedTitle].string length] == 0);
  calls.togglePause = savedPause;
  calls.stopRecording = savedStop;

  /* Ending the session while its detail is open reloads it: the committed
   * transcript replaces the live text and Delete comes back. */
  card = [calls valueForKey:@"recordingCard"];
  assert(card);
  NSClickGestureRecognizer *openAgain = (NSClickGestureRecognizer *)card.gestureRecognizers.firstObject;
  [NSApp sendAction:openAgain.action to:openAgain.target from:openAgain];
  pump_run_loop(0.6);
  assert([[calls valueForKey:@"detailTab"] integerValue] == 1);
  assert(view_with_identifier(recordingDetail, @"detailPause"));
  assert(!view_with_identifier(recordingDetail, @"detailDelete"));
  assert(view_has_text(recordingDetail, @"English sentence 2 about the rollback."));

  /* Ending the session replaces the card with the call's archive row. */
  app->state = ASCOLTO_STATE_IDLE;
  app->session_paused = false;
  app->files.database_session = 0;
  app->session_start_epoch_s = 0;
  app->call_meta.calendar_title[0] = '\0';
  ascolto_live_app_publish_snapshot(app);
  pump_run_loop(2.5);
  /* The open detail keeps its call: no live controls, Delete back and the
   * committed turns instead of the live ones. */
  assert(!view_with_identifier(recordingDetail, @"detailPause"));
  assert(!view_with_identifier(recordingDetail, @"detailStop"));
  assert(view_with_identifier(recordingDetail, @"detailDelete"));
  assert(view_has_text(recordingDetail, @"Great, let's lock that in."));
  [calls performSelector:@selector(back:) withObject:nil];
  pump_run_loop(0.8);
  assert(![calls valueForKey:@"recordingCard"]);
  NSView *row = detail_card_for(calls, session);
  assert(row && [row.accessibilityLabel isEqual:@"Design review"]);
}

/* Ticket 05: the Transcript tab renders the canonical turns, one colour per
 * speaker shared with the Dettagli column, and a call without kept audio says
 * so instead of offering audio or cloud controls. */
static NSString *avatar_colour(NSView *view) {
  NSColor *fill = [(AscoltoFillView *)view fillColor];
  __block NSString *text = nil;
  [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
    NSColor *rgb = [fill colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
    text = [NSString stringWithFormat:@"%.2f/%.2f/%.2f", rgb.redComponent,
                                      rgb.greenComponent, rgb.blueComponent];
  }];
  return text;
}

static void collect_avatars(NSView *view, NSString *prefix,
                            NSMutableArray<NSString *> *labels,
                            NSMutableArray<NSString *> *colours) {
  if ([view.identifier hasPrefix:prefix]) {
    [labels addObject:[view.identifier substringFromIndex:prefix.length]];
    [colours addObject:avatar_colour(view)];
  }
  for (NSView *child in view.subviews) collect_avatars(child, prefix, labels, colours);
}

/* Audio and cloud controls: speaker names are buttons too, but they belong to
 * reading a transcript and need no kept audio. */
static NSInteger action_button_count(NSView *view) {
  NSInteger count = [view isKindOfClass:NSButton.class] &&
                    ![view.identifier hasPrefix:@"turnSpeaker:"] ? 1 : 0;
  for (NSView *child in view.subviews) count += action_button_count(child);
  return count;
}

static void verify_transcript_tab(AscoltoSettingsWindow *mainWindow,
                                  AscoltoCallsViewController *calls,
                                  NSString *previews, int64_t session,
                                  int64_t no_audio_session) {
  NSView *detail = [calls valueForKey:@"detailContainer"];
  click_tab(detail, @"detailTabTranscript");

  /* Turns in time order: the fixture inserted them shuffled and one speaker
   * speaks twice. */
  NSMutableArray<NSString *> *turnLabels = [NSMutableArray array];
  NSMutableArray<NSString *> *turnColours = [NSMutableArray array];
  collect_avatars(detail, @"turnAvatar:", turnLabels, turnColours);
  assert(turnLabels.count == 5);
  assert(([turnLabels isEqual:@[@"SPEAKER_1", @"ME", @"SPEAKER_2", @"SPEAKER_3", @"SPEAKER_1"]]));
  assert(view_has_text(detail, @"Parlante 1") && view_has_text(detail, @"Parlante 3"));
  assert(view_has_text(detail, @"Tu"));
  for (NSString *time in @[@"00:12", @"00:41", @"01:05", @"01:32", @"01:48"])
    assert(view_has_text(detail, time));
  assert(view_has_text(detail, @"Great, let's lock that in."));

  /* One colour per speaker, and the Dettagli column uses the same ones. */
  assert([turnColours[0] isEqual:turnColours[4]]);
  assert(![turnColours[0] isEqual:turnColours[2]]);
  NSMutableDictionary<NSString *, NSString *> *colourByLabel = [NSMutableDictionary dictionary];
  for (NSUInteger index = 0; index < turnLabels.count; index++)
    colourByLabel[turnLabels[index]] = turnColours[index];
  NSMutableArray<NSString *> *columnLabels = [NSMutableArray array];
  NSMutableArray<NSString *> *columnColours = [NSMutableArray array];
  collect_avatars(detail, @"detailAvatar:", columnLabels, columnColours);
  assert(columnLabels.count == 4);
  for (NSUInteger index = 0; index < columnLabels.count; index++)
    assert([columnColours[index] isEqual:colourByLabel[columnLabels[index]]]);

  /* A kept recording needs no explanation line. */
  assert(!view_with_identifier(detail, @"transcriptAudioStatus"));
  assert(!view_has_text(detail, @"Audio non conservato"));
  write_detail_preview(mainWindow, mainWindow.window, @"call-detail-transcript.png", previews);

  /* No kept audio: a quiet note, no audio bar and no cloud action. */
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  open_detail_card(calls, no_audio_session);
  pump_run_loop(0.6);
  click_tab(detail, @"detailTabTranscript");
  assert(view_has_text(detail, @"Cantiere sito"));
  assert(view_has_text(detail, @"Il sopralluogo"));
  assert(view_has_text(detail, @"Porto io le planimetrie aggiornate."));
  NSTextField *status = (NSTextField *)view_with_identifier(detail, @"transcriptAudioStatus");
  assert(status && [status.stringValue isEqual:@"Audio non conservato"]);
  NSView *pane = view_with_identifier(detail, @"transcriptTab");
  assert(pane && action_button_count(pane) == 0);
  write_detail_preview(mainWindow, mainWindow.window, @"call-detail-transcript-no-audio.png", previews);

  /* Leave the call the rest of the detail checks continue with open, and check
   * that reopening it keeps the same order and colours. */
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  open_detail_card(calls, session);
  pump_run_loop(0.6);
  click_tab(detail, @"detailTabTranscript");
  NSMutableArray<NSString *> *againLabels = [NSMutableArray array];
  NSMutableArray<NSString *> *againColours = [NSMutableArray array];
  collect_avatars(detail, @"turnAvatar:", againLabels, againColours);
  assert(([againLabels isEqual:turnLabels]));
  assert(([againColours isEqual:turnColours]));
}

/* Ticket 13: a call whose transcript overflows the pane, so following playback
 * has something to scroll. Its own fixture keeps ticket 05's design call and
 * its five turns exactly as the board shows them. */
static int64_t seed_player_call(const char *directory) {
  NSString *root = @(directory);
  NSString *folder = [root stringByAppendingPathComponent:@"player-call"];
  NSString *audio = [folder stringByAppendingPathComponent:@"Audio/recording.m4a"];
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSFileManager *files = NSFileManager.defaultManager;
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Audio"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_m4a_fixture(audio.fileSystemRepresentation);
  write_text(transcript.fileSystemRepresentation, "# Riunione lunga\n");

  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Riunione lunga", local_day_ms(-2, 17, 0),
                                   local_day_ms(-2, 17, 10), NULL);
  int64_t me = insert_speaker(db, session, "ME");
  int64_t others = insert_speaker(db, session, "SPEAKER_1");
  /* Twelve turns, thirty seconds apart: the list is taller than its pane. */
  for (int index = 0; index < 12; index++) {
    char text[96];
    snprintf(text, sizeof(text), "Frase %d della riunione lunga.", index + 1);
    insert_utterance(db, session, index % 2 ? others : me,
                     (int64_t)index * 30000, (int64_t)index * 30000 + 24000, text);
  }
  insert_artifact(db, session, "audio_m4a", audio.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  sqlite3_close(db);
  return session;
}

static BOOL transcript_row_visible(NSScrollView *scroll, NSView *row) {
  if (!scroll || !row || !scroll.documentView) return NO;
  NSRect frame = [row convertRect:row.bounds toView:scroll.documentView];
  return NSContainsRect(NSInsetRect(scroll.contentView.bounds, 0, -1), frame);
}

/* Sends the row's own click gesture, the way the list cards are clicked. */
static void click_turn(NSView *detail, NSString *identifier) {
  NSView *row = view_with_identifier(detail, identifier);
  assert(row);
  NSClickGestureRecognizer *click = (NSClickGestureRecognizer *)row.gestureRecognizers.firstObject;
  assert(click && click.target && click.action);
  /* The recogniser is the sender, exactly as AppKit calls it. */
  [NSApp sendAction:click.action to:click.target from:click];
}

/* Ticket 13: play, pause, ten second skips, speed and a speaker timeline for
 * calls with kept audio; clicking a turn seeks, the playing turn is highlighted
 * and kept in view, and scrolling away offers the way back. The player's output
 * is the only substitute: ASCOLTO_SILENT_AUDIO=1 keeps the real timeline on the
 * wall clock, so nothing is ever played through a device. */
static void verify_audio_player(AscoltoSettingsWindow *mainWindow,
                               AscoltoCallsViewController *calls,
                               NSString *previews, int64_t design_session,
                               int64_t long_session) {
  NSWindow *window = mainWindow.window;
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [window.appearance performAsCurrentDrawingAppearance:^{
    [window setContentSize:NSMakeSize(1080, 720)];
    [mainWindow layoutSharedWindow];
    [window.contentView layoutSubtreeIfNeeded];
    NSView *detail = [calls valueForKey:@"detailContainer"];
    AscoltoCallPlayer *player = [calls valueForKey:@"player"];
    assert(!player || player.silent);

    /* The board's call: the bar stands where the design puts it. */
    open_detail_card(calls, design_session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    player = [calls valueForKey:@"player"];
    assert(player && player.silent && player.duration > 23 * 60 && player.duration < 25 * 60);
    NSView *bar = view_with_identifier(detail, @"audioBar");
    NSScrollView *scroll = [calls valueForKey:@"transcriptScroll"];
    assert(bar && scroll);

    NSButton *play = (NSButton *)view_with_identifier(detail, @"audioPlay");
    assert_round(play);
    NSButton *back = (NSButton *)view_with_identifier(detail, @"audioBack");
    NSButton *forward = (NSButton *)view_with_identifier(detail, @"audioForward");
    NSButton *speed = (NSButton *)view_with_identifier(detail, @"audioSpeed");
    NSTextField *elapsed = (NSTextField *)view_with_identifier(detail, @"audioElapsed");
    NSTextField *total = (NSTextField *)view_with_identifier(detail, @"audioTotal");
    assert(play && back && forward && speed && elapsed && total);
    /* Icon-only control: tooltip and accessibility label, in Italian copy. */
    assert([play.toolTip isEqual:@"Riproduci"] && [play.accessibilityLabel isEqual:@"Riproduci"]);
    assert([back.toolTip isEqual:@"10 secondi indietro"] && back.accessibilityLabel.length);
    assert([forward.toolTip isEqual:@"10 secondi avanti"] && forward.accessibilityLabel.length);
    assert([speed.toolTip isEqual:@"Velocità di riproduzione"]);
    assert([total.stringValue isEqual:@"24:00"]);
    assert([elapsed.stringValue isEqual:@"00:00"]);
    /* The timeline carries one speaker segment per turn on the call's length. */
    NSView *timeline = view_with_identifier(detail, @"audioTimeline");
    assert(timeline && [[timeline valueForKey:@"turns"] count] == 5);
    assert([[timeline valueForKey:@"slots"] count] == 5);
    assert(fabs([[timeline valueForKey:@"duration"] doubleValue] - 1440.0) < 1.0);
    assert(!player.playing && play.image != nil);

    /* Clicking a turn seeks there, plays and highlights it. */
    NSView *first = view_with_identifier(detail, @"turnRow:0");
    NSView *second = view_with_identifier(detail, @"turnRow:1");
    assert(first && second);
    assert([(AscoltoFillView *)first fillColor] == nil);
    click_turn(detail, @"turnRow:1");
    assert(player.playing);
    assert(fabs(player.position - 41.0) < 1.5);
    /* The playing turn carries the board's soft fill; the others do not. */
    assert([(AscoltoFillView *)second fillColor] != nil);
    assert([(AscoltoFillView *)first fillColor] == nil);
    assert([second.accessibilityValue isEqual:@"In riproduzione"] && !first.accessibilityValue);
    assert([play.toolTip isEqual:@"Pausa"] && [play.accessibilityLabel isEqual:@"Pausa"]);
    assert([elapsed.stringValue isEqual:@"00:41"] || [elapsed.stringValue isEqual:@"00:42"]);
    write_detail_preview(mainWindow, window, @"call-detail-transcript-playing.png", previews);

    /* Ten second skips and the speed control act on the same timeline. */
    [back performClick:nil];
    assert(fabs(player.position - 31.0) < 1.5);
    [forward performClick:nil];
    assert(fabs(player.position - 41.0) < 1.5);
    [speed performClick:nil];
    assert(player.rate > 1.4 && player.rate < 1.6 && [speed.title isEqual:@"1.5×"]);
    [speed performClick:nil];
    assert(player.rate > 1.9 && [speed.title isEqual:@"2×"]);
    [speed performClick:nil];
    assert(player.rate == 1.0 && [speed.title isEqual:@"1×"]);
    [play performClick:nil];
    assert(!player.playing && [play.toolTip isEqual:@"Riproduci"]);

    /* A long call: the playing turn is kept in the visible part of the list. */
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, long_session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    player = [calls valueForKey:@"player"];
    scroll = [calls valueForKey:@"transcriptScroll"];
    NSView *far = view_with_identifier(detail, @"turnRow:9");
    assert(player && scroll && far);
    assert(!transcript_row_visible(scroll, far));
    click_turn(detail, @"turnRow:9");
    assert(fabs(player.position - 270.0) < 1.5);
    assert(transcript_row_visible(scroll, far));
    assert([far.accessibilityValue isEqual:@"In riproduzione"]);

    /* Scrolling away stops the follow and offers the way back. */
    NSButton *wayBack = (NSButton *)view_with_identifier(detail, @"transcriptBack");
    assert(wayBack && wayBack.hidden);
    [scroll.contentView scrollToPoint:NSMakePoint(0, 0)];
    [scroll reflectScrolledClipView:scroll.contentView];
    assert(!wayBack.hidden);
    assert([wayBack.title containsString:@"Torna al punto in ascolto"]);
    assert(!transcript_row_visible(scroll, far));
    /* The highlight stays on the turn being played while the list is free. */
    assert([far.accessibilityValue isEqual:@"In riproduzione"]);
    write_detail_preview(mainWindow, window, @"call-detail-transcript-scrolled.png", previews);

    [wayBack performClick:nil];
    assert(wayBack.hidden);
    assert(transcript_row_visible(scroll, far));

    /* Leaving the call releases the output and the timer. */
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    assert([calls valueForKey:@"player"] == nil);
  }];
}

/* Ticket 06: live translation is the Live transcript (Others only, its own
 * segmentation), so segments pair with the canonical Others turn they overlap
 * most. Segment times count from each runtime's start, so the start event says
 * where that runtime sat on the recording. */
static void translation_append_text(NSString *path, NSString *text) {
  NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!file) {
    assert([NSFileManager.defaultManager createFileAtPath:path contents:NSData.data attributes:nil]);
    file = [NSFileHandle fileHandleForWritingAtPath:path];
  }
  assert(file);
  [file seekToEndOfFile];
  [file writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
  [file closeFile];
}

static NSString *translation_start_line(double offset_s) {
  return [NSString stringWithFormat:
      @"{\"event\":\"live_translation_start\",\"provisional\":true,"
      @"\"source_language\":\"auto\",\"target_language\":\"it\","
      @"\"start_offset_s\":%.3f,\"model\":\"apple\"}\n", offset_s];
}

/* Events written before the offset field existed read as offset 0. */
static NSString *legacy_translation_start_line(void) {
  return @"{\"event\":\"live_translation_start\",\"provisional\":true,"
         @"\"source_language\":\"auto\",\"target_language\":\"it\","
         @"\"model\":\"apple\"}\n";
}

static NSString *translation_segment_line(double start_s, double end_s,
                                          NSString *original, NSString *italian) {
  return [NSString stringWithFormat:
      @"{\"event\":\"live_translation\",\"provisional\":true,\"channel\":\"SYS\","
      @"\"speaker\":\"Altri\",\"start_s\":%.3f,\"end_s\":%.3f,\"text\":\"%@\","
      @"\"language\":\"en\",\"translation\":{\"target_language\":\"it\","
      @"\"text\":\"%@\",\"model\":\"apple\",\"status\":\"ok\"}}\n",
      start_s, end_s, original, italian];
}

static int64_t insert_speaker_channel(sqlite3 *db, int64_t session, const char *channel,
                                 const char *label) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO speakers(session_id,channel,label) VALUES(?1,?2,?3)",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_text(statement, 2, channel, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 3, label, -1, SQLITE_TRANSIENT);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  return sqlite3_last_insert_rowid(db);
}

static void insert_utterance_channel(sqlite3 *db, int64_t session, int64_t speaker,
                                const char *channel, int64_t start_ms, int64_t end_ms,
                                const char *text, const char *language) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO utterances(session_id,speaker_id,channel,start_ms,end_ms,"
      "text,language) VALUES(?1,?2,?3,?4,?5,?6,?7)",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_int64(statement, 2, speaker);
  sqlite3_bind_text(statement, 3, channel, -1, SQLITE_TRANSIENT);
  sqlite3_bind_int64(statement, 4, start_ms);
  sqlite3_bind_int64(statement, 5, end_ms);
  sqlite3_bind_text(statement, 6, text, -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 7, language, -1, SQLITE_TRANSIENT);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
}

/* Both channels transcribe the same thirty-second window, so a microphone turn
 * and an Others turn start on the same millisecond, as in a real call. */
static int64_t seed_simultaneous_call(const char *directory) {
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"simultaneous-call"];
  NSString *audio = [folder stringByAppendingPathComponent:@"Audio/recording.m4a"];
  assert([NSFileManager.defaultManager createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Audio"]
                                 withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_m4a_fixture(audio.fileSystemRepresentation);
  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Turni simultanei", local_day_ms(-3, 9, 0),
                                   local_day_ms(-3, 9, 2), NULL);
  int64_t me = insert_speaker_channel(db, session, "MIC", "ME");
  int64_t others = insert_speaker_channel(db, session, "SYS", "SPEAKER_1");
  insert_utterance_channel(db, session, others, "SYS", 30000, 60000, "Ok, incredibile.", "it");
  insert_utterance_channel(db, session, me, "MIC", 30000, 60000, "Thank you.", "en");
  insert_utterance_channel(db, session, others, "SYS", 60000, 90000, "Sí, sí. Sí, Arvivo. Gracias, Arvivo.", "es");
  insert_utterance_channel(db, session, me, "MIC", 60000, 90000, "Obrigado.", "pt");
  insert_artifact(db, session, "audio_m4a", audio.fileSystemRepresentation, "ready");
  sqlite3_close(db);
  return session;
}

/* Clicking a turn highlights that turn, not another one that starts on the
 * same millisecond on the other channel. */
static void verify_simultaneous_turns(AscoltoCallsViewController *calls, int64_t session) {
  NSView *detail = [calls valueForKey:@"detailContainer"];
  open_detail_card(calls, session);
  pump_run_loop(0.6);
  click_tab(detail, @"detailTabTranscript");
  NSView *rows[4];
  for (int index = 0; index < 4; index++) {
    rows[index] = view_with_identifier(detail, [NSString stringWithFormat:@"turnRow:%d", index]);
    assert(rows[index]);
  }
  for (int clicked = 0; clicked < 4; clicked++) {
    click_turn(detail, [NSString stringWithFormat:@"turnRow:%d", clicked]);
    pump_run_loop(0.4);
    for (int index = 0; index < 4; index++) {
      BOOL playing = [rows[index].accessibilityValue isEqual:@"In riproduzione"];
      if (playing != (index == clicked))
        fprintf(stderr, "simultaneous_turns: clicked %d, row %d playing=%d\n", clicked, index, playing);
      assert(playing == (index == clicked));
    }
  }
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
}


/* The board's call, recorded in English, plus a short call with a microphone
 * turn that live translation never covers. */
static int64_t seed_translation_call(const char *directory, int64_t *mic_session) {
  NSString *root = @(directory);
  NSString *folder = [root stringByAppendingPathComponent:@"translation-call"];
  NSString *audio = [folder stringByAppendingPathComponent:@"Audio/recording.m4a"];
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *translation = [folder stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
  NSFileManager *files = NSFileManager.defaultManager;
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Audio"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Live-translation"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_m4a_fixture(audio.fileSystemRepresentation);
  write_text(transcript.fileSystemRepresentation,
      "# Trascrizione\n\n[00:12] Luca: We should ship the beta next week.\n");

  /* Translation was on from 8 s, off, then on again at 60 s. Each runtime's
   * segment times restart at zero, so the start events place them. */
  translation_append_text(translation, translation_start_line(8.0));
  translation_append_text(translation,
      @"{\"event\":\"live_translation\",\"channel\":\"SYS\",\"turn\":1,\"start_s\":5,\"end_s\":10,\"text\":\"Beta draft\"}\n"
      "{\"event\":\"refined\",\"channel\":\"SYS\",\"turns\":[{\"turn\":1,\"text\":\"We should ship the beta next week.\"}]}\n"
      "{\"event\":\"translated\",\"channel\":\"SYS\",\"turn\":1,\"translation\":{\"status\":\"ok\",\"text\":\"Dovremmo rilasciare la beta la prossima settimana.\"}}\n");
  translation_append_text(translation, translation_segment_line(
      34.0, 40.0, @"I need to test the rollback first.",
      @"Devo prima testare il rollback."));
  translation_append_text(translation, translation_segment_line(
      35.0, 37.0, @"I need to test the rollback first.",
      @"E provo il piano B."));
  translation_append_text(translation, translation_start_line(60.0));
  translation_append_text(translation,
      @"{\"event\":\"live_translation\",\"channel\":\"SYS\",\"turn\":1,\"start_s\":6,\"end_s\":12,\"text\":\"Let’s make a decision by Friday.\"}\n"
      "{\"event\":\"translated\",\"channel\":\"SYS\",\"turn\":1,\"translation\":{\"status\":\"ok\",\"text\":\"Prendiamo una decisione entro venerdì.\"}}\n");
  translation_append_text(translation, translation_segment_line(
      33.0, 39.0, @"I can send the client demo on Tuesday.",
      @"Posso inviare la demo al cliente martedì."));
  translation_append_text(translation, translation_segment_line(
      50.0, 55.0, @"Great, let's lock that in.", @"Perfetto, fissiamolo."));
  /* Fifteen minutes in there is no turn to hold these words. */
  translation_append_text(translation, translation_segment_line(
      300.0, 305.0, @"Unmatched segment", @"Questa frase non ha un turno."));

  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Design review", local_day_ms(0, 14, 30),
                                   local_day_ms(0, 14, 54), "{\"local_model\":\"whistle\"}");
  int64_t me = insert_speaker(db, session, "ME");
  int64_t luca = insert_speaker(db, session, "SPEAKER_1");
  int64_t elena = insert_speaker(db, session, "SPEAKER_2");
  int64_t sara = insert_speaker(db, session, "SPEAKER_3");
  insert_utterance_lang(db, session, luca, 12000, 16000,
                        "We should ship the beta next week.", "en");
  insert_utterance_lang(db, session, me, 41000, 46000,
                        "I need to test the rollback first.", "en");
  insert_utterance_lang(db, session, elena, 65000, 70000,
                        "Let's make a decision by Friday.", "en");
  insert_utterance_lang(db, session, sara, 92000, 97000,
                        "I can send the client demo on Tuesday.", "en");
  insert_utterance_lang(db, session, luca, 108000, 112000,
                        "Great, let's lock that in.", "en");
  insert_artifact(db, session, "audio_m4a", audio.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  /* The cloud worker needs the exported JSONL as well as the audio. */
  NSString *exported = [folder stringByAppendingPathComponent:@"transcript.jsonl"];
  write_text(exported.fileSystemRepresentation,
      "{\"event\":\"utterance\",\"channel\":\"SYS\",\"start_s\":5,\"end_s\":10,"
      "\"text\":\"We should ship the beta next week.\"}\n");
  insert_artifact(db, session, "transcript_jsonl", exported.fileSystemRepresentation, "ready");

  /* One microphone turn and one turn of the others: the segment over the
   * microphone never reaches the transcript view. */
  NSString *micFolder = [root stringByAppendingPathComponent:@"mic-note-call"];
  NSString *micTranscript = [micFolder stringByAppendingPathComponent:@"transcript.md"];
  NSString *micTranslation = [micFolder stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
  assert([files createDirectoryAtPath:[micFolder stringByAppendingPathComponent:@"Live-translation"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_text(micTranscript.fileSystemRepresentation, "# Nota vocale\n");
  translation_append_text(micTranslation, legacy_translation_start_line());
  translation_append_text(micTranslation, translation_segment_line(
      4.0, 6.0, @"I added the call notes myself.",
      @"Questa traduzione non deve comparire."));
  translation_append_text(micTranslation, translation_segment_line(
      9.5, 12.5, @"Thanks, I will review them.", @"Grazie, le rivedrò."));
  translation_append_text(micTranslation, translation_segment_line(
      40.0, 42.0, @"No turn here", @"Nessun turno qui."));

  int64_t note = insert_session(db, "Nota vocale", local_day_ms(0, 11, 0),
                                local_day_ms(0, 11, 5), NULL);
  int64_t author = insert_speaker_channel(db, note, "MIC", "ME");
  int64_t others = insert_speaker_channel(db, note, "SYS", "SPEAKER_1");
  insert_utterance_channel(db, note, author, "MIC", 3000, 7000,
                      "I added the call notes myself.", "en");
  insert_utterance_channel(db, note, others, "SYS", 9000, 13000,
                      "Thanks, I will review them.", "en");
  insert_artifact(db, note, "transcript_md", micTranscript.fileSystemRepresentation, "ready");
  sqlite3_close(db);
  *mic_session = note;
  return session;
}

/* Ticket 06: the selector appears only for translated calls; both languages put
 * the Italian under the original, a single language stays compact, and the
 * approved pairing rule holds. */
static void verify_translation_tab(AscoltoSettingsWindow *mainWindow,
                                   AscoltoCallsViewController *calls,
                                   NSString *previews, int64_t session,
                                   int64_t mic_session, int64_t plain_session) {
  NSWindow *window = mainWindow.window;
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [window.appearance performAsCurrentDrawingAppearance:^{
    [window setContentSize:NSMakeSize(1080, 720)];
    [mainWindow layoutSharedWindow];
    [window.contentView layoutSubtreeIfNeeded];
    NSView *detail = [calls valueForKey:@"detailContainer"];

    /* A call without live translation keeps the plain turns and no selector. */
    open_detail_card(calls, plain_session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    assert(!view_with_identifier(detail, @"translationSelector"));
    assert(view_has_text(detail, @"We should ship the beta next week."));

    /* The translated call offers the three views, Entrambi by default. */
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabActivity");
    assert(view_has_text(detail, @"Traduzione live"));
    assert(view_has_text(detail, @"Completata"));
    click_tab(detail, @"detailTabTranscript");
    NSView *selector = view_with_identifier(detail, @"translationSelector");
    assert(selector && [[calls valueForKey:@"translationMode"] integerValue] == 1);
    NSButton *originalButton = (NSButton *)view_with_identifier(detail, @"translationMode:0");
    NSButton *bothButton = (NSButton *)view_with_identifier(detail, @"translationMode:1");
    NSButton *italianButton = (NSButton *)view_with_identifier(detail, @"translationMode:2");
    assert(originalButton && bothButton && italianButton);
    assert([originalButton.title isEqual:@"Originale"]);
    assert([bothButton.title isEqual:@"Entrambi"]);
    assert([italianButton.title isEqual:@"Italiano"]);
    assert([bothButton.accessibilityValue isEqual:@"Selezionato"]);
    assert(!originalButton.accessibilityValue && !italianButton.accessibilityValue);
    assert([originalButton.accessibilityLabel isEqual:@"Originale"]);

    /* Both languages: the original, then its Italian in the quieter voice.
     * Segments pair by the offset of the runtime that wrote them, and two
     * segments of one turn read together. */
    assert(view_has_text(detail, @"We should ship the beta next week."));
    assert(view_has_text(detail, @"I need to test the rollback first."));
    NSTextField *firstItalian = (NSTextField *)view_with_identifier(detail, @"turnTranslation:0");
    NSTextField *rollbackItalian = (NSTextField *)view_with_identifier(detail, @"turnTranslation:1");
    assert(firstItalian && [firstItalian.stringValue isEqual:@"Dovremmo rilasciare la beta la prossima settimana."]);
    assert(rollbackItalian && [rollbackItalian.stringValue isEqual:@"Devo prima testare il rollback. E provo il piano B."]);
    assert(firstItalian.font.pointSize < [AscoltoTheme bodyFont].pointSize);
    __block NSColor *translationInk = nil;
    [window.appearance performAsCurrentDrawingAppearance:^{
      translationInk = [firstItalian.textColor colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
    }];
    /* The translation is the quieter voice under the original, as on the board. */
    assert(fabs(translationInk.redComponent - 100.0 / 255.0) < 0.02 &&
           fabs(translationInk.greenComponent - 118.0 / 255.0) < 0.02 &&
           fabs(translationInk.blueComponent - 109.0 / 255.0) < 0.02);
    for (NSInteger index = 0; index < 5; index++)
      assert(view_with_identifier(detail, [NSString stringWithFormat:@"turnTranslation:%ld", (long)index]));
    assert(view_has_text(detail, @"Prendiamo una decisione entro venerdì."));
    assert(view_has_text(detail, @"Posso inviare la demo al cliente martedì."));
    assert(view_has_text(detail, @"Perfetto, fissiamolo."));
    assert(!view_has_text(detail, @"Questa frase non ha un turno."));
    [window.contentView layoutSubtreeIfNeeded];
    [calls.view layoutSubtreeIfNeeded];
    CGFloat bothHeight = NSHeight(((NSView *)view_with_identifier(detail, @"turnRow:1")).frame);
    write_detail_preview(mainWindow, window, @"call-detail-transcript-both.png", previews);

    /* Italiano: only the translation, on one compact line per turn. */
    [italianButton performClick:nil];
    pump_run_loop(0.1);
    assert([[calls valueForKey:@"translationMode"] integerValue] == 2);
    assert(!view_has_text(detail, @"We should ship the beta next week."));
    assert(!view_has_text(detail, @"I need to test the rollback first."));
    assert(view_has_text(detail, @"Dovremmo rilasciare la beta la prossima settimana."));
    assert(view_has_text(detail, @"Devo prima testare il rollback. E provo il piano B."));
    assert(!view_with_identifier(detail, @"turnTranslation:0"));
    italianButton = (NSButton *)view_with_identifier(detail, @"translationMode:2");
    assert([italianButton.accessibilityValue isEqual:@"Selezionato"]);
    [window.contentView layoutSubtreeIfNeeded];
    [calls.view layoutSubtreeIfNeeded];
    assert(NSHeight(((NSView *)view_with_identifier(detail, @"turnRow:1")).frame) < bothHeight - 12);
    write_detail_preview(mainWindow, window, @"call-detail-transcript-italian.png", previews);

    /* Originale: the English words alone, compact again. */
    [(NSButton *)view_with_identifier(detail, @"translationMode:0") performClick:nil];
    pump_run_loop(0.1);
    assert([[calls valueForKey:@"translationMode"] integerValue] == 0);
    assert(view_has_text(detail, @"We should ship the beta next week."));
    assert(!view_has_text(detail, @"Dovremmo rilasciare la beta la prossima settimana."));
    assert(!view_has_text(detail, @"Devo prima testare il rollback. E provo il piano B."));
    assert(!view_with_identifier(detail, @"turnTranslation:1"));
    write_detail_preview(mainWindow, window, @"call-detail-transcript-original.png", previews);

    /* The microphone turn keeps its original: translation covers the others. */
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, mic_session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    assert(view_with_identifier(detail, @"translationSelector"));
    /* No kept audio: the quiet note shares the row with the selector. */
    NSTextField *note = (NSTextField *)view_with_identifier(detail, @"transcriptAudioStatus");
    assert(note && [note.stringValue isEqual:@"Audio non conservato"]);
    [(NSButton *)view_with_identifier(detail, @"translationMode:2") performClick:nil];
    pump_run_loop(0.1);
    assert(view_has_text(detail, @"I added the call notes myself."));
    assert(view_has_text(detail, @"Grazie, le rivedrò."));
    assert(!view_has_text(detail, @"Questa traduzione non deve comparire."));
    assert(!view_has_text(detail, @"Nessun turno qui."));
    write_detail_preview(mainWindow, window, @"call-detail-transcript-mic-turn.png", previews);

    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    assert([calls valueForKey:@"player"] == nil);
  }];
}

/* Ticket 07: rename in place and delete through the Trash. The fixture call
 * keeps its own folder plus one local retranscription version, so deleting it
 * must take the whole call away.
 *
 * The delete confirmation is a sibling of the page caches in the window, so its
 * own render is drawn over the composition; it is the real view, not a redraw. */
static void write_window_preview(AscoltoSettingsWindow *mainWindow, NSView *overlay,
                                 NSString *name, NSString *previews) {
  [mainWindow layoutSharedWindow];
  NSWindow *window = mainWindow.window;
  [window.contentView layoutSubtreeIfNeeded];
  NSView *sidebar = [mainWindow valueForKey:@"sidebar"];
  NSView *page = [mainWindow valueForKey:@"page"];
  [sidebar layoutSubtreeIfNeeded];
  [page layoutSubtreeIfNeeded];
  [window displayIfNeeded];
  NSSize size = NSMakeSize(NSWidth(sidebar.bounds) + NSWidth(page.bounds),
                           MAX(NSHeight(sidebar.bounds), NSHeight(page.bounds)));
  NSBitmapImageRep *out = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
      pixelsWide:size.width pixelsHigh:size.height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
      isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  NSBitmapImageRep *left = [sidebar bitmapImageRepForCachingDisplayInRect:sidebar.bounds];
  [sidebar cacheDisplayInRect:sidebar.bounds toBitmapImageRep:left];
  NSBitmapImageRep *right = [page bitmapImageRepForCachingDisplayInRect:page.bounds];
  [page cacheDisplayInRect:page.bounds toBitmapImageRep:right];

  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:out];
  [[NSColor windowBackgroundColor] setFill];
  NSRectFill(NSMakeRect(0, 0, size.width, size.height));
  [left drawInRect:NSMakeRect(0, size.height - NSHeight(sidebar.bounds), NSWidth(sidebar.bounds), NSHeight(sidebar.bounds))];
  [right drawInRect:NSMakeRect(NSWidth(sidebar.bounds), size.height - NSHeight(page.bounds), NSWidth(page.bounds), NSHeight(page.bounds))
           fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
  /* Draw the confirmation straight into the final context: it covers the real
   * sidebar and page, and an intermediate cache would colour-convert it. */
  NSRect frame = [overlay convertRect:overlay.bounds toView:nil];
  NSAffineTransform *shift = [NSAffineTransform transform];
  [shift translateXBy:NSMinX(frame) yBy:NSMinY(frame)];
  [shift concat];
  [overlay displayRectIgnoringOpacity:overlay.bounds inContext:NSGraphicsContext.currentContext];
  [NSGraphicsContext restoreGraphicsState];
  NSData *png = [out representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  assert(png.length > 0);
  NSBitmapImageRep *check = [NSBitmapImageRep imageRepWithData:png];
  assert(check.pixelsWide == 1080 && check.pixelsHigh == 720);
  assert([png writeToFile:[previews stringByAppendingPathComponent:name] atomically:YES]);
}

static NSString *delete_call_folder_name(const char *directory) {
  return [NSString stringWithFormat:@"delete-call-%@",
                  [@(directory) lastPathComponent]];
}

/* A saved recap belongs to a recap job; the artifact row references it and a
 * database trigger keeps that relationship from blocking the delete. */
static int64_t seed_recap_job(sqlite3 *db, int64_t session) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO recap_jobs(session_id,provider_code_snapshot,model_id_snapshot,"
      "model_label_snapshot,language,input_hash,phase,task,attempt,status,"
      "queued_at_ms,started_at_ms,finished_at_ms) VALUES(?1,'openrouter',"
      "'fixture/model','Fixture model','it',?2,'final','recap',1,'completed',?3,?3,?3)",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_text(statement, 2,
      "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", -1,
      SQLITE_STATIC);
  sqlite3_bind_int64(statement, 3, ascolto_db_now_ms());
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  return sqlite3_last_insert_rowid(db);
}

static void insert_job_artifact(sqlite3 *db, int64_t session, int64_t job,
                                const char *kind, const char *path) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO artifacts(session_id,recap_job_id,kind,path,state,created_at_ms) "
      "VALUES(?1,?2,?3,?4,'ready',?5)", -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  sqlite3_bind_int64(statement, 2, job);
  sqlite3_bind_text(statement, 3, kind, -1, SQLITE_STATIC);
  sqlite3_bind_text(statement, 4, path, -1, SQLITE_TRANSIENT);
  sqlite3_bind_int64(statement, 5, ascolto_db_now_ms());
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
}

static int64_t seed_delete_call(const char *directory, int64_t *version_session) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *folder = [@(directory) stringByAppendingPathComponent:delete_call_folder_name(directory)];
  NSString *data = [folder stringByAppendingPathComponent:@"Data"];
  NSString *audio = [folder stringByAppendingPathComponent:@"Audio"];
  NSString *version = [[data stringByAppendingPathComponent:@"Local-transcription-history"]
      stringByAppendingPathComponent:@"version-20261120"];
  assert([files createDirectoryAtPath:audio withIntermediateDirectories:YES attributes:nil error:NULL]);
  assert([files createDirectoryAtPath:version withIntermediateDirectories:YES attributes:nil error:NULL]);
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *recap = [folder stringByAppendingPathComponent:@"recap.md"];
  NSString *jsonl = [data stringByAppendingPathComponent:@"transcript.jsonl"];
  NSString *recording = [audio stringByAppendingPathComponent:@"recording.m4a"];
  NSString *versionTranscript = [version stringByAppendingPathComponent:@"transcript.md"];
  NSString *finalRecap = [folder stringByAppendingPathComponent:@"recap-final.md"];
  for (NSString *path in @[transcript, recap, jsonl, recording, versionTranscript, finalRecap])
    assert([@"# Fixture\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Call da eliminare", local_day_ms(0, 11, 0),
                                   local_day_ms(0, 11, 20), "{}");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "recap_md", recap.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "transcript_jsonl", jsonl.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "audio_m4a", recording.fileSystemRepresentation, "ready");
  insert_job_artifact(db, session, seed_recap_job(db, session), "recap_md",
                      finalRecap.fileSystemRepresentation);
  int64_t speaker = insert_speaker(db, session, "SPEAKER_1");
  insert_utterance(db, session, speaker, 1000, 2000, "Questa call verra' eliminata.");
  char metadata[128];
  snprintf(metadata, sizeof(metadata),
           "{\"native_transcription_source_session\":%lld}", (long long)session);
  int64_t versionID = insert_session(db, "Call da eliminare", local_day_ms(0, 12, 0),
                                     local_day_ms(0, 12, 20), metadata);
  insert_artifact(db, versionID, "transcript_md", versionTranscript.fileSystemRepresentation, "ready");
  insert_utterance(db, versionID, insert_speaker(db, versionID, "SPEAKER_1"), 1000, 2000,
                   "Versione locale della stessa call.");
  sqlite3_close(db);
  *version_session = versionID;
  return session;
}

static NSString *stored_title(const char *directory, int64_t session) {
  sqlite3 *db = open_database(directory);
  sqlite3_stmt *query = NULL;
  NSString *title = nil;
  if (sqlite3_prepare_v2(db, "SELECT coalesce(call_title,'') FROM sessions WHERE id=?1",
                         -1, &query, NULL) == SQLITE_OK) {
    sqlite3_bind_int64(query, 1, session);
    if (sqlite3_step(query) == SQLITE_ROW)
      title = sqlite3_column_text(query, 0) ? @((const char *)sqlite3_column_text(query, 0)) : @"";
    sqlite3_finalize(query);
  }
  sqlite3_close(db);
  return title;
}

/* Type into the real field editor; Return and Escape go through its key
 * bindings, exactly as they do for a user. */
static void edit_title(AscoltoCallsViewController *calls, NSWindow *window,
                       NSString *text) {
  NSTextField *field = (NSTextField *)view_with_identifier([calls valueForKey:@"detailContainer"],
                                                          @"detailTitleField");
  assert(field && field.isEditable);
  [window makeFirstResponder:field];
  NSTextView *editor = (NSTextView *)field.currentEditor;
  assert(editor);
  [editor selectAll:nil];
  if (text.length)
    [editor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
  else
    [editor setString:@""];
}

static void press_title_key(AscoltoCallsViewController *calls, NSWindow *window,
                            NSString *characters, unsigned short keyCode) {
  NSTextField *field = (NSTextField *)view_with_identifier([calls valueForKey:@"detailContainer"],
                                                          @"detailTitleField");
  [window makeFirstResponder:field];
  NSTextView *editor = (NSTextView *)field.currentEditor;
  assert(editor);
  NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                             modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                              windowNumber:window.windowNumber context:nil
                               characters:characters charactersIgnoringModifiers:characters
                                 isARepeat:NO keyCode:keyCode];
  [editor keyDown:event];
}

/* Legacy archives keep calls side by side in one folder: deleting one must
 * move only its own files, never the folder or another call's. */
static void verify_delete_flat_legacy(const char *directory) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"legacy-flat"];
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Audio"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  NSString *suffix = [@(directory) lastPathComponent];
  NSString *gone = [folder stringByAppendingPathComponent:[suffix stringByAppendingString:@"-gone.md"]];
  NSString *kept = [folder stringByAppendingPathComponent:[suffix stringByAppendingString:@"-kept.md"]];
  for (NSString *path in @[gone, kept])
    assert([@"# Fixture\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
  sqlite3 *db = open_database(directory);
  int64_t first = insert_session(db, "Legacy da eliminare", local_day_ms(-3, 9, 0), local_day_ms(-3, 9, 5), "{}");
  int64_t second = insert_session(db, "Legacy da tenere", local_day_ms(-3, 10, 0), local_day_ms(-3, 10, 5), "{}");
  insert_artifact(db, first, "transcript_md", gone.fileSystemRepresentation, "ready");
  insert_artifact(db, second, "transcript_md", kept.fileSystemRepresentation, "ready");
  sqlite3_close(db);

  __block BOOL done = NO, deleted = NO;
  __block NSArray<NSString *> *moved = nil;
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  AscoltoDeleteCall(config, first, ^(BOOL ok, NSArray<NSString *> *trashedPaths) {
    deleted = ok;
    moved = trashedPaths;
    done = YES;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!done && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  assert(done && deleted);
  assert(![files fileExistsAtPath:gone]);
  assert([files fileExistsAtPath:kept]);
  assert([files fileExistsAtPath:folder]);
  assert(moved.count == 1);
  for (NSString *path in moved) assert([files removeItemAtPath:path error:NULL]);
  puts("Delete in a shared legacy folder... PASS");
}

/* A former archive root can hold one call's transcript.md next to files no call
 * owns. Ownership needs positive evidence: the call's own transcript inside, and
 * nothing foreign beside it. */
static void verify_delete_shared_root(const char *directory) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *root = [@(directory) stringByAppendingPathComponent:@"former-root"];
  NSMutableArray<NSString *> *foreign = [NSMutableArray array];
  for (NSString *name in @[@"Data", @"Audio", @"Recap-history"]) {
    NSString *child = [root stringByAppendingPathComponent:name];
    assert([files createDirectoryAtPath:child withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *path = [child stringByAppendingPathComponent:@"someone-elses.txt"];
    assert([@"Unrelated document" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    [foreign addObject:path];
  }
  NSString *transcript = [root stringByAppendingPathComponent:@"transcript.md"];
  assert([@"Transcript" writeToFile:transcript atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Root condivisa", local_day_ms(-4, 9, 0),
                                   local_day_ms(-4, 9, 5), "{}");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  sqlite3_close(db);

  __block BOOL done = NO, deleted = NO;
  __block NSArray<NSString *> *moved = nil;
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  AscoltoDeleteCall(config, session, ^(BOOL ok, NSArray<NSString *> *trashedPaths) {
    deleted = ok;
    moved = trashedPaths;
    done = YES;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!done && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  assert(done && deleted);
  assert(![files fileExistsAtPath:transcript]);
  for (NSString *path in foreign)
    assert([[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] isEqual:@"Unrelated document"]);
  assert(moved.count == 1);
  for (NSString *path in moved) assert([files removeItemAtPath:path error:NULL]);
  puts("Delete in a shared root keeps unowned files... PASS");
}

/* A call's own images, its correction history and an emptied Screenshots
 * folder belong to the call: the whole folder moves to the Trash at once. */
static void verify_delete_call_with_images(const char *directory) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  for (int variant = 0; variant < 3; variant++) {
    NSString *folder = [@(directory) stringByAppendingPathComponent:
        [NSString stringWithFormat:@"images-call-%d", variant]];
    NSString *screenshots = [folder stringByAppendingPathComponent:@"Screenshots"];
    assert([files createDirectoryAtPath:screenshots withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
    assert([@"Transcript" writeToFile:transcript atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSString *edits = [folder stringByAppendingPathComponent:@"transcript-edits.jsonl"];
    assert([@"{\"event\":\"edit\"}\n" writeToFile:edits atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSString *image = [screenshots stringByAppendingPathComponent:@"Schermata.png"];
    sqlite3 *db = open_database(directory);
    int64_t session = insert_session(db, "Con immagini", local_day_ms(-5, 9, 0), local_day_ms(-5, 9, 5), "{}");
    insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
    for (NSString *path in @[screenshots, edits]) {
      struct stat st;
      assert(!lstat(path.fileSystemRepresentation, &st));
      char *sql = sqlite3_mprintf("INSERT INTO call_aux_files VALUES(%lld,%Q,%Q,%lld,%lld)",
          session, [path isEqual:edits] ? "edit_history" : "image_directory",
          path.fileSystemRepresentation, (sqlite3_int64)st.st_dev, (sqlite3_int64)st.st_ino);
      assert(sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK);
      sqlite3_free(sql);
    }
    if (variant == 2) {
      assert([@"Unrelated replacement" writeToFile:edits atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
      assert([@"External image" writeToFile:image atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
      char *sql = sqlite3_mprintf("INSERT INTO call_images(session_id,path,offset_ms,source,created_at_ms,external_source)"
                                 " VALUES(%lld,%Q,1000,'dropped',1,1)", session, image.fileSystemRepresentation);
      assert(sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK);
      sqlite3_free(sql);
    } else if (variant == 0) {
      assert([@"png" writeToFile:image atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
      char sql[2048];
      snprintf(sql, sizeof(sql), "INSERT INTO call_images(session_id,path,offset_ms,source,created_at_ms)"
               " VALUES(%lld,'%s',1000,'dropped',1)", (long long)session, image.fileSystemRepresentation);
      assert(sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK);
    }
    sqlite3_close(db);

    __block BOOL done = NO, deleted = NO;
    __block NSArray<NSString *> *moved = nil;
    AscoltoDeleteCall(config, session, ^(BOOL ok, NSArray<NSString *> *trashedPaths) {
      deleted = ok;
      moved = trashedPaths;
      done = YES;
    });
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!done && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
    assert(done && deleted);
    if (variant == 2) {
      assert([[NSString stringWithContentsOfFile:edits encoding:NSUTF8StringEncoding error:NULL] isEqual:@"Unrelated replacement"]);
      assert([[NSString stringWithContentsOfFile:image encoding:NSUTF8StringEncoding error:NULL] isEqual:@"External image"]);
      assert(![files fileExistsAtPath:transcript]);
    } else {
      assert(![files fileExistsAtPath:folder]);
    }
    assert(moved.count == 1);
    for (NSString *path in moved) assert([files removeItemAtPath:path error:NULL]);
  }
  puts("Delete moves a call folder with its images, edit history and empty Screenshots... PASS");
}

/* A failed row transaction leaves every original file in place. */
static void verify_delete_restores_on_failure(const char *directory) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"restore-call"];
  assert([files createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL]);
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *recap = [folder stringByAppendingPathComponent:@"recap.md"];
  NSString *notes = [folder stringByAppendingPathComponent:@"notes.txt"];
  for (NSString *path in @[transcript, recap, notes])
    assert([@"# Fixture\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Da ripristinare", local_day_ms(-5, 9, 0),
                                   local_day_ms(-5, 9, 5), "{}");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "recap_md", recap.fileSystemRepresentation, "ready");
  sqlite3_close(db);

  /* Abort the deletion after the filesystem plan is journaled in its transaction. */
  sqlite3 *blocked = open_database(directory);
  assert(!sqlite3_exec(blocked,
      "CREATE TRIGGER fixture_block_delete BEFORE DELETE ON sessions "
      "BEGIN SELECT RAISE(ABORT,'fixture_block_delete'); END", NULL, NULL, NULL));
  sqlite3_close(blocked);
  __block BOOL done = NO, deleted = YES;
  __block NSArray<NSString *> *moved = @[ @"stale" ];
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  AscoltoDeleteCall(config, session, ^(BOOL ok, NSArray<NSString *> *trashedPaths) {
    deleted = ok;
    moved = trashedPaths;
    done = YES;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!done && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  sqlite3 *unblock = open_database(directory);
  assert(!sqlite3_exec(unblock, "DROP TRIGGER fixture_block_delete", NULL, NULL, NULL));
  sqlite3_close(unblock);
  assert(done && !deleted);
  assert(moved.count == 0);
  assert([files fileExistsAtPath:transcript]);
  assert([files fileExistsAtPath:recap]);
  assert([files fileExistsAtPath:notes]);
  assert(stored_title(directory, session) != nil);
  puts("Failed database delete preserves every original file... PASS");
}

static int count_rows(sqlite3 *db, NSString *query) {
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db, query.UTF8String, -1, &statement, NULL) == SQLITE_OK);
  assert(sqlite3_step(statement) == SQLITE_ROW);
  int value = sqlite3_column_int(statement, 0);
  sqlite3_finalize(statement);
  return value;
}

static void verify_pending_trash_recovery(const char *directory) {
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"trash-replay"];
  NSFileManager *files = NSFileManager.defaultManager;
  assert([files createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL]);
  NSString *tag = NSUUID.UUID.UUIDString;
  NSMutableArray<NSString *> *paths = [NSMutableArray array];
  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Trash journal", 100, 200, "{}");
  for (NSString *suffix in @[@"a", @"b", @"c"]) {
    NSString *path = [folder stringByAppendingPathComponent:[tag stringByAppendingString:suffix]];
    assert([suffix writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    insert_artifact(db, session, "transcript_md", path.fileSystemRepresentation, "ready");
    [paths addObject:path];
  }
  NSString *away = [folder stringByAppendingString:@"-unavailable"];
  assert([files moveItemAtPath:folder toPath:away error:NULL]);
  __block BOOL refused = NO;
  AscoltoDeleteCall(config, session, ^(BOOL ok, NSArray<NSString*>* destinations) {
    assert(!ok && !destinations.count); refused = YES;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!refused && limit.timeIntervalSinceNow > 0) pump_run_loop(0.02);
  assert(refused && stored_title(directory, session));
  assert([files moveItemAtPath:away toPath:folder error:NULL]);
  /* Capture the real serialized plan, then reopen with the same durable state
     as a process interrupted after one of its three Trash moves. */
  assert(!sqlite3_exec(db, "CREATE TABLE fixture_saved_trash(key TEXT,value TEXT); "
      "CREATE TRIGGER fixture_capture_trash AFTER INSERT ON native_settings "
      "WHEN NEW.key GLOB 'macos.trash.*' BEGIN INSERT INTO fixture_saved_trash VALUES(NEW.key,NEW.value); END;",
      NULL, NULL, NULL));
  sqlite3_close(db);
  __block NSArray<NSString *> *moved = nil;
  AscoltoDeleteCall(config, session, ^(BOOL ok, NSArray<NSString *> *destinations) {
    assert(ok); moved = destinations;
  });
  limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!moved && limit.timeIntervalSinceNow > 0) pump_run_loop(0.02);
  assert(moved.count == 3);
  NSMutableDictionary* trash = [NSMutableDictionary dictionary];
  for (NSString *path in moved) trash[path.lastPathComponent] = path;
  for (NSUInteger i = 0; i < paths.count; i += 2)
    assert([files moveItemAtPath:trash[paths[i].lastPathComponent] toPath:paths[i] error:NULL]);
  assert([@"Replacement" writeToFile:paths[1] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
  db = open_database(directory);
  int64_t survivor = insert_session(db, "Another call", 300, 400, "{}");
  insert_artifact(db, survivor, "transcript_md", paths[2].fileSystemRepresentation, "ready");
  assert(!sqlite3_exec(db, "DROP TRIGGER fixture_capture_trash; INSERT INTO native_settings "
      "SELECT key,value FROM fixture_saved_trash; DROP TABLE fixture_saved_trash", NULL, NULL, NULL));
  sqlite3_close(db);

  /* All files on an unavailable volume stay pending across a reopen. */
  assert([files moveItemAtPath:folder toPath:away error:NULL]);
  __block NSArray *pending = nil;
  AscoltoRetryPendingTrash(config, ^(NSArray<NSString*>* p){ pending = p; });
  limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!pending && limit.timeIntervalSinceNow > 0) pump_run_loop(0.02);
  assert(pending.count == 3);
  assert([files moveItemAtPath:away toPath:folder error:NULL]);
  pending = nil;
  AscoltoRetryPendingTrash(config, ^(NSArray<NSString*>* p){ pending = p; });
  limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!pending && limit.timeIntervalSinceNow > 0) pump_run_loop(0.02);
  assert(pending && !pending.count);
  assert(![files fileExistsAtPath:paths[0]]);
  assert([[NSString stringWithContentsOfFile:paths[1] encoding:NSUTF8StringEncoding error:NULL] isEqual:@"Replacement"]);
  assert([[NSString stringWithContentsOfFile:paths[2] encoding:NSUTF8StringEncoding error:NULL] isEqual:@"c"]);
  db = open_database(directory);
  assert(count_rows(db, @"SELECT count(*) FROM native_settings WHERE key GLOB 'macos.trash.*'") == 0);
  sqlite3_close(db);
  for (NSString *path in moved) if ([files fileExistsAtPath:path]) assert([files removeItemAtPath:path error:NULL]);
  puts("An interrupted Trash plan resumes, preserving replacements and re-registered files... PASS");
}

static void verify_delete_busy_family(const char *directory) {
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  sqlite3 *db = open_database(directory);
  int64_t parent = insert_session(db, "Source", 100, 200, "{}");
  char metadata[128];
  snprintf(metadata, sizeof(metadata), "{\"native_transcription_source_session\":%lld}", (long long)parent);
  int64_t child = insert_session(db, "Version", 100, 200, metadata);
  char sql[512];
  snprintf(sql, sizeof(sql), "INSERT INTO native_transcription_jobs(session_id,state,model_id,language,keywords,"
      "diarizer_threshold,mic_path,sys_path,queued_at_ms,owner) VALUES(%lld,'running','whistle','auto','',"
      "0.5,'/tmp/fixture-mic','/tmp/fixture-sys',100,'test')", (long long)child);
  assert(!sqlite3_exec(db, sql, NULL, NULL, NULL));
  sqlite3_close(db);
  __block BOOL done = NO;
  AscoltoDeleteCall(config, parent, ^(BOOL ok, NSArray<NSString*>* moved) {
    assert(!ok && !moved.count); done = YES;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!done && limit.timeIntervalSinceNow > 0) pump_run_loop(0.02);
  assert(done && stored_title(directory, parent) && stored_title(directory, child));
  puts("Deletion preserves a source with an active child writer... PASS");
}

/* A caption at the end of a large live file must still reach its turn: the old
 * reader cut the file at 4 MiB and silently dropped everything after it. */
static void verify_long_live_file(const char *directory) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"long-live-call"];
  NSString *audio = [folder stringByAppendingPathComponent:@"Audio/recording.m4a"];
  NSString *transcript = [folder stringByAppendingPathComponent:@"transcript.md"];
  NSString *live = [folder stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Audio"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  assert([files createDirectoryAtPath:[folder stringByAppendingPathComponent:@"Live-translation"]
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  write_m4a_fixture(audio.fileSystemRepresentation);
  write_text(transcript.fileSystemRepresentation, "# Trascrizione\n\n[05:00] Altri: The final decision.\n");
  NSMutableString *body = [NSMutableString string];
  [body appendString:translation_start_line(0.0)];
  for (int index = 0; index < 60000; index++)
    [body appendFormat:@"{\"event\":\"live_translation\",\"provisional\":true,\"channel\":\"SYS\","
        "\"speaker\":\"Altri\",\"start_s\":%.3f,\"end_s\":%.3f,\"text\":\"filler\","
        "\"language\":\"en\",\"translation\":{\"target_language\":\"it\","
        "\"text\":\"riempitivo\",\"status\":\"ok\"}}\n", index * 0.001, index * 0.001 + 0.001];
  [body appendString:translation_segment_line(300.0, 305.0, @"The final decision.", @"La decisione finale.")];
  /* Two speakers overlap; their workers finish the second MIC turn and a
   * historical SYS event before publishing the first MIC turn. */
  [body appendString:@"{\"event\":\"live_translation\",\"channel\":\"MIC\",\"start_s\":500,\"end_s\":501,\"translation\":{\"text\":\"mic-later\"}}\n"];
  [body appendString:@"{\"event\":\"live_translation\",\"start_s\":400,\"end_s\":401,\"translation\":{\"text\":\"legacy-system\"}}\n"];
  [body appendString:@"{\"event\":\"live_translation\",\"channel\":\"MIC\",\"start_s\":400,\"end_s\":401,\"translation\":{\"text\":\"mic-earlier\"}}\n"];
  assert([body writeToFile:live atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
  assert([files attributesOfItemAtPath:live error:NULL].fileSize > 4 * 1024 * 1024);

  sqlite3 *db = open_database(directory);
  int64_t session = insert_session(db, "Chiamata lunga", local_day_ms(-6, 9, 0),
                                   local_day_ms(-6, 9, 6), "{}");
  int64_t others = insert_speaker(db, session, "SPEAKER_1");
  insert_utterance(db, session, others, 300000, 305000, "The final decision.");
  int64_t mic = insert_speaker_channel(db, session, "MIC", "ME");
  insert_utterance_channel(db, session, mic, "MIC", 400000, 401000, "First microphone turn.", "en");
  insert_utterance_channel(db, session, others, "SYS", 400000, 401000, "Other speaker overlaps.", "en");
  insert_utterance_channel(db, session, mic, "MIC", 500000, 501000, "Second microphone turn.", "en");
  insert_artifact(db, session, "transcript_md", transcript.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "audio_m4a", audio.fileSystemRepresentation, "ready");
  sqlite3_close(db);

  __block AscoltoCallDetail *detail = nil;
  __block BOOL done = NO;
  NSString *config = [@(directory) stringByAppendingPathComponent:@"config.json"];
  AscoltoLoadCallDetail(config, session, ^(AscoltoCallDetail *loaded) {
    detail = loaded;
    done = YES;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:30];
  while (!done && limit.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  assert(done && detail);
  assert(detail.translated && !detail.translationTruncated);
  NSString *paired = nil;
  for (AscoltoCallTurn *turn in detail.turns)
    if (turn.startMS == 300000) paired = turn.translation;
  assert([paired isEqual:@"La decisione finale."]);
  assert(detail.turns.count == 4);
  assert([detail.turns[1].translation isEqual:@"mic-earlier"]);
  assert([detail.turns[2].translation isEqual:@"legacy-system"]);
  assert([detail.turns[3].translation isEqual:@"mic-later"]);
  puts("Long live file: the last caption still reaches its turn... PASS");
}

static void verify_archive_pages(AscoltoCallsViewController *calls, const char *directory) {
  sqlite3 *db = open_database(directory);
  assert(sqlite3_exec(db, "BEGIN", NULL, NULL, NULL) == SQLITE_OK);
  for (int i = 0; i < 205; i++) insert_session(db, "Paging fixture", 100, 200, NULL);
  int64_t oldest = insert_session(db, "Paging oldest", 0, 100, NULL);
  insert_utterance(db, oldest, insert_speaker(db, oldest, "ME"), 10, 20, "Unique archive needle");
  assert(sqlite3_exec(db, "COMMIT", NULL, NULL, NULL) == SQLITE_OK);
  sqlite3_close(db);
  search_calls(calls, @"Paging fixture");
  assert(call_cards(calls).count == 50 && !detail_card_for(calls, oldest));
  [calls openSession:oldest];
  wait_for(^BOOL { return [[calls valueForKey:@"selected"] sessionID] == oldest; });
  click_tab([calls valueForKey:@"detailContainer"], @"detailBack");
  search_calls(calls, @"Paging");
  NSMutableSet *identifiers = [NSMutableSet set];
  while (true) {
    for (NSView *card in call_cards(calls)) [identifiers addObject:card.identifier];
    assert(identifiers.count == call_cards(calls).count);
    NSButton *more = (NSButton *)view_with_identifier(calls.view, @"callListMore");
    if (!more) break;
    [more performClick:nil];
    wait_for_call_list(calls);
  }
  assert(identifiers.count == 206);
  search_calls(calls, @"ARCHIVE needle");
  assert(call_cards(calls).count == 1 && detail_card_for(calls, oldest));
  open_detail_card(calls, oldest);
  pump_run_loop(.3);
  assert(view_has_text([calls valueForKey:@"detailContainer"], @"Unique archive needle"));
  click_tab([calls valueForKey:@"detailContainer"], @"detailBack");

  /* A failed delete remains checked. Retrying the last checked card clears selection. */
  NSView *card = detail_card_for(calls, oldest);
  void (^check)(AscoltoCallRecord *) = [card valueForKey:@"longPressed"];
  check([card valueForKey:@"record"]);
  NSView *bar = view_with_identifier(calls.view, @"selectionBar");
  db = open_database(directory);
  char *block = sqlite3_mprintf("CREATE TRIGGER keep_checked BEFORE DELETE ON sessions WHEN old.id=%lld BEGIN SELECT RAISE(ABORT,'keep'); END", oldest);
  assert(!sqlite3_exec(db,block,NULL,NULL,NULL));
  sqlite3_free(block);
  NSButton *remove = (NSButton *)view_with_identifier(bar, @"selectionDelete");
  [remove performClick:nil];
  [(NSButton *)view_with_identifier(calls.view.window.contentView, @"deleteConfirm") performClick:nil];
  wait_for(^BOOL { return [[[calls valueForKey:@"selectionCount"] stringValue] containsString:@"Cestino"]; });
  assert([[calls valueForKey:@"checkedSessions"] containsObject:@(oldest)] && !bar.hidden);
  assert(!sqlite3_exec(db,"DROP TRIGGER keep_checked",NULL,NULL,NULL));
  sqlite3_close(db);
  [remove performClick:nil];
  [(NSButton *)view_with_identifier(calls.view.window.contentView, @"deleteConfirm") performClick:nil];
  wait_for(^BOOL { return bar.hidden && ![[calls valueForKey:@"searchPill"] isHidden] && !detail_card_for(calls, oldest); });
  assert([[calls valueForKey:@"checkedSessions"] count] == 0);
  [calls openSession:oldest];
  wait_for(^BOOL { return [[calls valueForKey:@"pendingOpenSession"] longLongValue] == 0; });
  assert(![calls valueForKey:@"selected"]);

  search_calls(calls, @"Paging fixture");
  NSView *first = call_cards(calls)[0], *second = call_cards(calls)[1];
  int64_t firstID = [[first valueForKey:@"record"] sessionID], secondID = [[second valueForKey:@"record"] sessionID];
  check = [first valueForKey:@"longPressed"];
  check([first valueForKey:@"record"]);
  NSClickGestureRecognizer *click = (NSClickGestureRecognizer *)second.gestureRecognizers.firstObject;
  [NSApp sendAction:click.action to:click.target from:second];
  assert([[calls valueForKey:@"checkedSessions"] count] == 2);
  [remove performClick:nil];
  [(NSButton *)view_with_identifier(calls.view.window.contentView, @"deleteConfirm") performClick:nil];
  wait_for(^BOOL { return bar.hidden && !detail_card_for(calls, firstID) && !detail_card_for(calls, secondID); });
  assert([[calls valueForKey:@"checkedSessions"] count] == 0);
  search_calls(calls, @"");
}

static void verify_rename_and_delete(AscoltoSettingsWindow *mainWindow,
                                     AscoltoCallsViewController *calls, NSString *previews,
                                     ascolto_live_app_t *app, const char *directory,
                                     int64_t designSession, int64_t deleteSession,
                                     int64_t versionSession) {
  NSWindow *window = mainWindow.window;
  NSView *detail = [calls valueForKey:@"detailContainer"];
  NSView *content = window.contentView;
  NSString *trash = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
  NSString *trashed = [trash stringByAppendingPathComponent:delete_call_folder_name(directory)];
  /* A previous interrupted run may have left the same fixture in the Trash. */
  if ([NSFileManager.defaultManager fileExistsAtPath:trashed])
    assert([NSFileManager.defaultManager removeItemAtPath:trashed error:NULL]);

  /* The list card's right click: open, rename, Finder and delete, in the
   * header's order. Rename lands on the call with its title in edit; delete
   * confirms over the list and Cancel keeps the call. */
  if ([calls valueForKey:@"selected"]) [calls performSelector:@selector(back:) withObject:nil];
  pump_run_loop(0.4);
  NSView *card = detail_card_for(calls, designSession);
  assert(card);
  NSEvent *rightClick = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSZeroPoint
                                      modifierFlags:0 timestamp:0 windowNumber:window.windowNumber
                                            context:nil eventNumber:0 clickCount:1 pressure:1];
  NSMenu *cardMenu = [card menuForEvent:rightClick];
  NSMutableArray<NSString *> *cardItems = [NSMutableArray array];
  for (NSMenuItem *item in cardMenu.itemArray)
    [cardItems addObject:item.isSeparatorItem ? @"-" : item.title];
  assert(([cardItems isEqual:@[@"Apri", @"Rinomina", @"Mostra nel Finder", @"-", @"Elimina…"]]));
  [cardMenu performActionForItemAtIndex:[cardMenu indexOfItemWithTitle:@"Elimina…"]];
  pump_run_loop(0.2);
  assert(![calls valueForKey:@"selected"]);
  NSView *listVeil = view_with_identifier(content, @"deleteConfirmation");
  assert(listVeil);
  [(NSButton *)view_with_identifier(listVeil, @"deleteCancel") performClick:nil];
  pump_run_loop(0.2);
  assert(!view_with_identifier(content, @"deleteConfirmation") && detail_card_for(calls, designSession));
  cardMenu = [detail_card_for(calls, designSession) menuForEvent:rightClick];
  [cardMenu performActionForItemAtIndex:[cardMenu indexOfItemWithTitle:@"Rinomina"]];
  pump_run_loop(0.6);
  assert([[calls valueForKey:@"selected"] sessionID] == designSession);
  assert([[calls valueForKey:@"renaming"] boolValue] && view_with_identifier(detail, @"detailRenameBox"));
  [calls performSelector:@selector(cancelRename)];
  pump_run_loop(0.2);
  [calls performSelector:@selector(back:) withObject:nil];
  pump_run_loop(0.4);

  /* Long press starts the multiple selection with that card; then a click
   * checks another instead of opening it. The search gives way to the
   * selection bar, Delete asks once for all of them and Escape ends it. */
  NSView *first = detail_card_for(calls, designSession);
  NSView *second = detail_card_for(calls, deleteSession);
  assert(first && second);
  void (^longPress)(AscoltoCallRecord *) = [first valueForKey:@"longPressed"];
  assert(longPress);
  longPress([first valueForKey:@"record"]);
  pump_run_loop(0.1);
  NSView *bar = view_with_identifier(calls.view, @"selectionBar");
  assert(bar && !bar.hidden && [[first valueForKey:@"checked"] boolValue]);
  assert(view_contains_text(bar, @"1 selezionata"));
  NSClickGestureRecognizer *secondClick = (NSClickGestureRecognizer *)second.gestureRecognizers.firstObject;
  [NSApp sendAction:secondClick.action to:secondClick.target from:second];
  pump_run_loop(0.1);
  assert(![calls valueForKey:@"selected"] && [[second valueForKey:@"checked"] boolValue]);
  assert(view_contains_text(bar, @"2 selezionate"));
  write_detail_preview(mainWindow, window, @"call-list-selection.png", previews);
  [(NSButton *)view_with_identifier(bar, @"selectionDelete") performClick:nil];
  pump_run_loop(0.2);
  NSView *bulkVeil = view_with_identifier(content, @"deleteConfirmation");
  assert(bulkVeil && view_contains_text(bulkVeil, @"Eliminare 2 call?"));
  [(NSButton *)view_with_identifier(bulkVeil, @"deleteCancel") performClick:nil];
  pump_run_loop(0.2);
  assert(detail_card_for(calls, designSession) && detail_card_for(calls, deleteSession));
  [calls performSelector:@selector(cancelOperation:) withObject:nil];
  pump_run_loop(0.1);
  assert(bar.hidden && ![[first valueForKey:@"checked"] boolValue]);

  /* The design call offers the three header actions with tooltip and label. */
  open_detail_card(calls, designSession);
  pump_run_loop(0.6);
  NSButton *rename = (NSButton *)view_with_identifier(detail, @"detailRename");
  NSButton *remove = (NSButton *)view_with_identifier(detail, @"detailDelete");
  assert_round(remove);
  assert(rename && rename.toolTip.length && rename.accessibilityLabel.length);
  assert(remove && remove.toolTip.length && remove.accessibilityLabel.length);

  /* Rename in place, as on the board: the title becomes a field and the meta
   * line becomes the keyboard hint. */
  [rename performClick:nil];
  pump_run_loop(0.1);
  NSTextField *field = (NSTextField *)view_with_identifier(detail, @"detailTitleField");
  assert(field && [field.stringValue isEqual:@"Design review"]);
  assert(view_has_text(detail, @"Invio per salvare · Esc per annullare"));
  assert(!view_with_identifier(detail, @"detailMeta"));
  NSTextView *editor = (NSTextView *)field.currentEditor;
  assert(editor);
  [editor setSelectedRange:NSMakeRange(field.stringValue.length, 0)];
  write_detail_preview(mainWindow, window, @"call-detail-rename.png", previews);
  /* Escape cancels the edit and nothing is written. */
  press_title_key(calls, window, @"\x1b", 53);
  pump_run_loop(0.1);
  assert(!view_with_identifier(detail, @"detailTitleField"));
  assert(view_with_identifier(detail, @"detailMeta"));
  assert(view_has_text(detail, @"Design review"));
  pump_run_loop(0.3);
  assert([stored_title(directory, designSession) isEqual:@"Design review"]);

  /* Delete confirms in the window and names the call; Annulla keeps it. */
  remove = (NSButton *)view_with_identifier(detail, @"detailDelete");
  [remove performClick:nil];
  pump_run_loop(0.1);
  NSView *veil = view_with_identifier(content, @"deleteConfirmation");
  assert(veil);
  assert(view_has_text(veil, @"Eliminare «Design review»?"));
  assert(view_has_text(veil, @"Audio, trascrizione e riassunto vengono spostati nel Cestino."));
  assert(view_has_text(veil, @"La call sparisce dall’elenco."));
  NSButton *cancel = (NSButton *)view_with_identifier(veil, @"deleteCancel");
  NSButton *confirm = (NSButton *)view_with_identifier(veil, @"deleteConfirm");
  assert(cancel && confirm);
  assert([confirm.title isEqual:@"Sposta nel Cestino"]);
  write_window_preview(mainWindow, veil, @"call-detail-delete.png", previews);
  [cancel performClick:nil];
  pump_run_loop(0.1);
  assert(!view_with_identifier(content, @"deleteConfirmation"));
  {
    sqlite3 *db = open_database(directory);
    char query[160];
    snprintf(query, sizeof(query), "SELECT count(*) FROM sessions WHERE id=%lld", (long long)designSession);
    assert(scalar(db, query) == 1);
    sqlite3_close(db);
  }
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  pump_run_loop(0.2);

  /* Rename of the fixture call: Return saves in the archive and on the card. */
  open_detail_card(calls, deleteSession);
  pump_run_loop(0.6);
  rename = (NSButton *)view_with_identifier(detail, @"detailRename");
  [rename performClick:nil];
  pump_run_loop(0.1);
  edit_title(calls, window, @"Call rinominata");
  press_title_key(calls, window, @"\r", 36);
  pump_run_loop(0.1);
  assert(!view_with_identifier(detail, @"detailTitleField"));
  assert(view_has_text(detail, @"Call rinominata"));
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (![stored_title(directory, deleteSession) isEqual:@"Call rinominata"] && deadline.timeIntervalSinceNow > 0)
    pump_run_loop(0.05);
  assert([stored_title(directory, deleteSession) isEqual:@"Call rinominata"]);
  pump_run_loop(0.4);
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  pump_run_loop(0.2);
  assert([detail_card_for(calls, deleteSession).accessibilityLabel isEqual:@"Call rinominata"]);

  /* An empty title restores the previous one instead of erasing the name. */
  open_detail_card(calls, deleteSession);
  pump_run_loop(0.4);
  rename = (NSButton *)view_with_identifier(detail, @"detailRename");
  [rename performClick:nil];
  pump_run_loop(0.1);
  edit_title(calls, window, @"");
  press_title_key(calls, window, @"\r", 36);
  pump_run_loop(0.1);
  assert(!view_with_identifier(detail, @"detailTitleField"));
  assert(view_has_text(detail, @"Call rinominata"));
  pump_run_loop(0.3);
  assert([stored_title(directory, deleteSession) isEqual:@"Call rinominata"]);

  /* Escape cancels a real edit: the old title is back on screen and on disk. */
  rename = (NSButton *)view_with_identifier(detail, @"detailRename");
  [rename performClick:nil];
  pump_run_loop(0.1);
  edit_title(calls, window, @"Titolo scartato");
  press_title_key(calls, window, @"\x1b", 53);
  pump_run_loop(0.3);
  assert(!view_with_identifier(detail, @"detailTitleField"));
  assert(view_has_text(detail, @"Call rinominata"));
  assert(!view_has_text(detail, @"Titolo scartato"));
  assert([stored_title(directory, deleteSession) isEqual:@"Call rinominata"]);
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  pump_run_loop(0.2);

  /* The call being recorded has no delete action at all, and the confirmation
   * itself refuses to open for it. Its list row becomes the recording card, so
   * open the detail first and let the reload refresh it in the live state. */
  open_detail_card(calls, deleteSession);
  pump_run_loop(0.6);
  app->files.database_session = deleteSession;
  app->state = ASCOLTO_STATE_RECORDING;
  ascolto_live_app_publish_snapshot(app);
  [mainWindow refreshNativeValues];
  [calls reload];
  pump_run_loop(0.6);
  assert(view_with_identifier(detail, @"detailRename"));
  assert(!view_with_identifier(detail, @"detailDelete"));
  [calls performSelector:@selector(confirmDelete:) withObject:nil];
  pump_run_loop(0.1);
  assert(!view_with_identifier(content, @"deleteConfirmation"));
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  pump_run_loop(0.2);
  app->state = ASCOLTO_STATE_IDLE;
  app->files.database_session = 0;
  ascolto_live_app_publish_snapshot(app);
  [mainWindow refreshNativeValues];
  [calls reload];
  pump_run_loop(0.4);

  /* Delete moves the call folder, versions included, to the Trash and drops
   * the rows; the list loses the call. */
  open_detail_card(calls, deleteSession);
  pump_run_loop(0.6);
  remove = (NSButton *)view_with_identifier(detail, @"detailDelete");
  assert(remove);
  [remove performClick:nil];
  pump_run_loop(0.1);
  veil = view_with_identifier(content, @"deleteConfirmation");
  assert(veil && view_has_text(veil, @"Eliminare «Call rinominata»?"));
  confirm = (NSButton *)view_with_identifier(veil, @"deleteConfirm");
  assert(confirm);
  [confirm performClick:nil];
  /* The delete runs off the UI thread; the detail closes when it is done. */
  NSView *detailContainer = [calls valueForKey:@"detailContainer"];
  deadline = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!detailContainer.isHidden && deadline.timeIntervalSinceNow > 0)
    pump_run_loop(0.05);
  assert(detailContainer.isHidden);
  pump_run_loop(0.4);
  assert(!detail_card_for(calls, deleteSession));
  assert(!view_with_identifier(content, @"deleteConfirmation"));
  {
    sqlite3 *db = open_database(directory);
    char query[320];
    snprintf(query, sizeof(query),
             "SELECT count(*) FROM sessions WHERE id=%lld OR (CASE WHEN json_valid(metadata_json)"
             " THEN json_extract(metadata_json,'$.native_transcription_source_session') END)=%lld",
             (long long)deleteSession, (long long)deleteSession);
    assert(scalar(db, query) == 0);
    snprintf(query, sizeof(query), "SELECT count(*) FROM sessions WHERE id=%lld", (long long)versionSession);
    assert(scalar(db, query) == 0);
    snprintf(query, sizeof(query), "SELECT count(*) FROM utterances WHERE session_id=%lld", (long long)deleteSession);
    assert(scalar(db, query) == 0);
    snprintf(query, sizeof(query), "SELECT count(*) FROM artifacts WHERE session_id=%lld", (long long)deleteSession);
    assert(scalar(db, query) == 0);
    /* A recap job and its artifacts go with the call too. */
    snprintf(query, sizeof(query), "SELECT count(*) FROM recap_jobs WHERE session_id=%lld", (long long)deleteSession);
    assert(scalar(db, query) == 0);
    sqlite3_close(db);
  }
  NSString *folder = [@(directory) stringByAppendingPathComponent:delete_call_folder_name(directory)];
  assert(![NSFileManager.defaultManager fileExistsAtPath:folder]);
  assert([NSFileManager.defaultManager fileExistsAtPath:trashed]);
  assert([NSFileManager.defaultManager fileExistsAtPath:
          [trashed stringByAppendingPathComponent:@"Audio/recording.m4a"]]);
  assert([NSFileManager.defaultManager fileExistsAtPath:
          [trashed stringByAppendingPathComponent:@"Data/Local-transcription-history/version-20261120/transcript.md"]]);
  /* Leave nothing of the fixture behind in the real Trash. */
  assert([NSFileManager.defaultManager removeItemAtPath:trashed error:NULL]);
}

/* Ticket 06: the artifact says where each runtime sat on the recording, so a
 * call translated from half-way still places its segments on the right turns.
 * At session start the offset is zero; the file is appended to on every start. */
static void verify_live_translation_offset(ascolto_live_app_t *app, const char *directory) {
  NSString *folder = [@(directory) stringByAppendingPathComponent:@"offset-call"];
  assert([NSFileManager.defaultManager createDirectoryAtPath:folder
          withIntermediateDirectories:YES attributes:nil error:NULL]);
  char saved_md[sizeof(app->files.md_path)];
  snprintf(saved_md, sizeof(saved_md), "%s", app->files.md_path);
  snprintf(app->files.md_path, sizeof(app->files.md_path), "%s/transcript.md",
           folder.fileSystemRepresentation);

  app->state = ASCOLTO_STATE_IDLE;
  ascolto_live_runtime_t *runtime = ascolto_live_runtime_start(app);
  assert(runtime);
  ascolto_live_runtime_stop(runtime);

  app->state = ASCOLTO_STATE_RECORDING;
  app->sys_chunks.total_samples_processed = 30 * ASCOLTO_SAMPLE_RATE;
  app->pending_audio_count[ASCOLTO_CHANNEL_SYS] = 160;
  runtime = ascolto_live_runtime_start(app);
  assert(runtime);
  ascolto_live_runtime_stop(runtime);
  app->pending_audio_count[ASCOLTO_CHANNEL_SYS] = 0;
  app->sys_chunks.total_samples_processed = 60 * ASCOLTO_SAMPLE_RATE;
  runtime = ascolto_live_runtime_start(app);
  assert(runtime);
  ascolto_live_runtime_stop(runtime);

  NSString *jsonl = [folder stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
  NSString *text = [NSString stringWithContentsOfFile:jsonl encoding:NSUTF8StringEncoding error:NULL];
  assert(text.length);
  NSMutableArray<NSNumber *> *offsets = [NSMutableArray array];
  for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
    if (![line containsString:@"live_translation_start"]) continue;
    NSDictionary *entry = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding]
                                                          options:0 error:NULL];
    assert([entry isKindOfClass:NSDictionary.class]);
    id offset = entry[@"start_offset_s"];
    assert([offset isKindOfClass:NSNumber.class]);
    [offsets addObject:offset];
  }
  assert(offsets.count == 3);
  assert(fabs(offsets[0].doubleValue) < 0.001);
  assert(fabs(offsets[1].doubleValue - 30.01) < 0.001);
  assert(fabs(offsets[2].doubleValue - 60.0) < 0.001);

  app->state = ASCOLTO_STATE_IDLE;
  app->sys_chunks.total_samples_processed = 0;
  snprintf(app->files.md_path, sizeof(app->files.md_path), "%s", saved_md);
}

/* Ticket 04: header, Summary, Activity and the Dettagli column on the real
 * window. Regeneration uses the real worker; no provider is connected, so it
 * stops before any network request. */
static void verify_call_detail(AscoltoSettingsWindow *mainWindow,
                               AscoltoCallsViewController *calls, NSString *previews,
                               int64_t session, int64_t files_session) {
  NSWindow *window = mainWindow.window;
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [window.appearance performAsCurrentDrawingAppearance:^{
    [window setContentSize:NSMakeSize(1080, 720)];
    [mainWindow layoutSharedWindow];
    [window.contentView layoutSubtreeIfNeeded];
    /* The strip under the transparent title bar is the window background: on
     * the calls screen it must be the screen colour, not a lighter band. */
    NSColor *strip = [window.backgroundColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *screen = [AscoltoTheme.screen colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    assert(fabs(strip.redComponent - screen.redComponent) < 0.002 &&
           fabs(strip.greenComponent - screen.greenComponent) < 0.002 &&
           fabs(strip.blueComponent - screen.blueComponent) < 0.002);

    open_detail_card(calls, session);
    pump_run_loop(0.6);
    NSView *detail = [calls valueForKey:@"detailContainer"];
    assert(!detail.hidden && [calls valueForKey:@"listPage"] != nil);
    assert([(NSView *)[calls valueForKey:@"listPage"] isHidden]);

    /* Header: date, time, duration, participants and language. */
    assert(view_has_text(detail, @"Design review"));
    assert(view_has_text(detail, @"Oggi"));
    assert(view_has_text(detail, @"14:30"));
    assert(view_has_text(detail, @"24 min"));
    assert(view_has_text(detail, @"4 partecipanti"));
    assert(view_has_text(detail, @"inglese"));
    NSTextField *meta = (NSTextField *)view_with_identifier(detail, @"detailMeta");
    assert(meta && [meta.stringValue containsString:@"Oggi"] &&
           [meta.stringValue containsString:@"14:30"] &&
           [meta.stringValue containsString:@"24 min"] &&
           [meta.stringValue containsString:@"4 partecipanti"] &&
           [meta.stringValue containsString:@"inglese"]);
    NSButton *reveal = (NSButton *)view_with_identifier(detail, @"detailShowInFinder");
    assert(reveal && reveal.toolTip.length && reveal.accessibilityLabel.length);

    /* Dettagli: participants, model and only the files that exist. */
    assert(view_has_text(detail, @"Dettagli"));
    assert(view_has_text(detail, @"Partecipanti"));
    assert(view_has_text(detail, @"Tu"));
    assert(view_has_text(detail, @"Parlante 1"));
    assert(view_has_text(detail, @"Modello di trascrizione"));
    assert(view_has_text(detail, @"Whistle · sul Mac"));
    assert(view_has_text(detail, @"File"));
    assert(view_has_text(detail, @"recording.m4a"));
    assert(view_has_text(detail, @"transcript.md"));
    assert(view_has_text(detail, @"recap.md"));
    assert(view_has_text(detail, @"live-translation.jsonl"));

    /* Summary is the landing tab and holds its own regeneration action. */
    NSButton *regenerate = (NSButton *)view_with_identifier(detail, @"regenerateSummary");
    assert(regenerate && regenerate.enabled);
    assert(view_has_text(detail, @"Sintesi"));
    assert(view_has_text(detail, @"La migrazione è quasi completa"));
    assert(view_has_text(detail, @"Decisioni"));
    assert(view_has_text(detail, @"Azioni"));
    assert(view_has_text(detail, @"Preparare il piano di rollback"));
    assert(view_has_text(detail, @"Luca"));
    assert(view_has_text(detail, @"Punti aperti"));
    /* Timing citations stay in the artifact, never in the reading view. */
    assert(!view_has_text(detail, @"[00:"));
    assert(!view_has_text(detail, @"SPEAKER_1; local"));
    write_detail_preview(mainWindow, window, @"call-detail-summary.png", previews);

    /* Transcript tab keeps the reading view (ticket 05 renders its turns). */
    click_tab(detail, @"detailTabTranscript");
    assert(view_has_text(detail, @"We should ship the beta next week."));
    verify_transcript_tab(mainWindow, calls, previews, session, files_session);

    /* Activity: what happened. Diagnostics moved into the header's menu, so
     * the tab itself has no copy button and no privacy footnote. */
    click_tab(detail, @"detailTabActivity");
    assert(view_has_text(detail, @"Cosa è successo a questa call"));
    assert(view_has_text(detail, @"Registrazione"));
    assert(view_has_text(detail, @"Trascrizione"));
    /* A header-only live file is not a completed translation. */
    assert(!view_has_text(detail, @"Traduzione live"));
    assert(view_has_text(detail, @"Riassunto"));
    assert(view_has_text(detail, @"Completata"));
    assert(view_has_text(detail, @"Completato"));
    assert(!view_with_identifier(detail, @"copyDiagnostics"));
    assert(!view_has_text(detail, @"La diagnostica non contiene audio né testo della call."));
    NSButton *transcribe = (NSButton *)view_with_identifier(detail, @"retranscribeCall");
    assert(transcribe && [transcribe.title isEqualToString:@"Ritrascrivi sul Mac"]);
    write_detail_preview(mainWindow, window, @"call-detail-activity.png", previews);

    /* Details list only files that exist: the stale recap artifact is hidden
     * while the saved note stays visible. */
    NSButton *back = (NSButton *)view_with_identifier(detail, @"detailBack");
    assert(back);
    [back performClick:nil];
    open_detail_card(calls, files_session);
    pump_run_loop(0.6);
    assert(view_has_text(detail, @"Cantiere sito"));
    assert(view_has_text(detail, @"note-cantiere.md"));
    assert(!view_has_text(detail, @"recap-cantiere.md"));
    assert(!view_has_text(detail, @"recording.m4a"));

    /* Regenerate: progress while the worker runs, not repeatable meanwhile. */
    back = (NSButton *)view_with_identifier(detail, @"detailBack");
    assert(back);
    [back performClick:nil];
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabSummary");
    regenerate = (NSButton *)view_with_identifier(detail, @"regenerateSummary");
    assert(regenerate && regenerate.enabled);
    NSOperationQueue *providerQueue = [calls valueForKey:@"providerQueue"];
    providerQueue.suspended = YES;
    [regenerate performClick:nil];
    assert(providerQueue.operationCount == 1);
    regenerate = (NSButton *)view_with_identifier(detail, @"regenerateSummary");
    assert(regenerate && !regenerate.enabled);
    assert(view_with_identifier(detail, @"recapProgress"));
    assert(view_has_text(detail, @"Generazione del riassunto in corso"));
    write_detail_preview(mainWindow, window, @"call-detail-regenerating.png", previews);
    [regenerate performClick:nil];
    assert(providerQueue.operationCount == 1);

    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, files_session);
    pump_run_loop(0.3);
    assert(!view_with_identifier(detail, @"recapProgress"));
    assert([(NSButton *)view_with_identifier(detail, @"regenerateSummary") isEnabled]);
    providerQueue.suspended = NO;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    NSDictionary *messages = [calls valueForKey:@"summaryMessages"];
    while (!messages[@(session)] && deadline.timeIntervalSinceNow > 0) pump_run_loop(0.05);
    NSString *resultMessage = messages[@(session)];
    assert(resultMessage.length && !view_has_text(detail, resultMessage));
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, session);
    pump_run_loop(0.3);
    assert(view_has_text(detail, resultMessage));
    assert([(NSButton *)view_with_identifier(detail, @"regenerateSummary") isEnabled]);
    assert(!view_with_identifier(detail, @"recapProgress"));

    /* Back returns to the grouped list. */
    back = (NSButton *)view_with_identifier(detail, @"detailBack");
    [back performClick:nil];
    assert(detail.hidden && ![(NSView *)[calls valueForKey:@"listPage"] isHidden]);
  }];
}

/* Ticket 22: the overflow menu copies diagnostics from every tab and the
 * Activity tab's Trascrizione row drives local re-transcription. The real
 * enqueue runs against this temporary archive; the deferred worker is not
 * started, so the new version stays queued and no model is loaded. */
static void copy_diagnostics_from_menu(NSView *detail) {
  NSButton *more = (NSButton *)view_with_identifier(detail, @"detailMore");
  assert(more && more.menu);
  NSMenuItem *item = more.menu.itemArray.firstObject;
  assert(item && item.target && item.action);
  [NSApp sendAction:item.action to:item.target from:item];
}

/* The open menu is its own window; compose its real AppKit text over the
 * board's surface (menu material is drawn by the window server). */
static void write_menu_preview(NSMenu *menu, NSView *anchor, NSString *name,
                               NSString *previews) {
  /* A menu only tracks while its window is key. */
  [NSApp activateIgnoringOtherApps:YES];
  [anchor.window makeKeyAndOrderFront:nil];
  [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  __block NSBitmapImageRep *captured = nil;
  for (int attempt = 0; attempt < 2 && !captured; attempt++) {
    __block NSTimer *poll = nil;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
    poll = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *value) {
      (void)value;
      for (NSWindow *window in NSApp.windows) {
        BOOL popup = window.level == NSPopUpMenuWindowLevel ||
                     [window.className containsString:@"Menu"];
        if (!window.isVisible || !popup || !window.contentView) continue;
        NSView *content = window.contentView;
        NSBitmapImageRep *rep = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
        [content cacheDisplayInRect:content.bounds toBitmapImageRep:rep];
        if (!rep) continue;
        captured = rep;
        break;
      }
      if (captured || deadline.timeIntervalSinceNow <= 0) {
        [poll invalidate];
        [menu cancelTracking];
      }
    }];
    [[NSRunLoop mainRunLoop] addTimer:poll forMode:NSRunLoopCommonModes];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMidX(anchor.bounds), 0) inView:anchor];
    [poll invalidate];
  }
  NSBitmapImageRep *card = nil;
  if (captured) {
    /* The menu material belongs to the window server and is not in the cached
     * layer; compose the real item text over the board's card surface. */
    CGFloat width = captured.pixelsWide, height = captured.pixelsHigh;
    card = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
        isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:card];
    [[NSColor whiteColor] setFill];
    NSRectFill(NSMakeRect(0, 0, width, height));
    [captured drawInRect:NSMakeRect(0, 0, width, height)];
    [[NSColor colorWithWhite:0 alpha:0.14] setStroke];
    [NSBezierPath strokeRect:NSInsetRect(NSMakeRect(0, 0, width, height), 0.5, 0.5)];
    [NSGraphicsContext restoreGraphicsState];
  } else {
    /* Without a tracking session (a background test process can be refused
     * activation) draw the menu item's own attributed title. */
    NSAttributedString *title = menu.itemArray.firstObject.attributedTitle;
    NSSize size = [title size];
    CGFloat width = ceil(size.width) + 32, height = ceil(size.height) + 20;
    card = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
        isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:card];
    [[NSColor whiteColor] setFill];
    NSRectFill(NSMakeRect(0, 0, width, height));
    [title drawAtPoint:NSMakePoint(16, 10)];
    [[NSColor colorWithWhite:0 alpha:0.14] setStroke];
    [NSBezierPath strokeRect:NSInsetRect(NSMakeRect(0, 0, width, height), 0.5, 0.5)];
    [NSGraphicsContext restoreGraphicsState];
  }
  assert(card);
  NSData *png = [card representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  assert(png && [png writeToFile:[previews stringByAppendingPathComponent:name] atomically:YES]);
}

static void write_sheet_preview(AscoltoSettingsWindow *mainWindow, NSWindow *sheet,
                                NSString *name, NSString *previews) {
  [mainWindow layoutSharedWindow];
  [mainWindow.window.contentView layoutSubtreeIfNeeded];
  [[(NSViewController *)[mainWindow valueForKey:@"calls"] view] layoutSubtreeIfNeeded];
  [mainWindow.window displayIfNeeded];
  /* A sheet disables its parent, and the cached page then renders blank. Use
   * the Activity screenshot written just before opening it as the backdrop. */
  NSData *basePNG = [NSData dataWithContentsOfFile:[previews stringByAppendingPathComponent:@"call-detail-activity.png"]];
  if (!basePNG) basePNG = shared_window_png(mainWindow);
  NSBitmapImageRep *baseRep = [NSBitmapImageRep imageRepWithData:basePNG];
  NSView *content = sheet.contentView;
  NSBitmapImageRep *sheetRep = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
  [content cacheDisplayInRect:content.bounds toBitmapImageRep:sheetRep];
  assert(baseRep && sheetRep);
  /* The board dims the parent more than the default sheet does. */
  CGImageRef base = baseRep.CGImage, sheetImage = sheetRep.CGImage;
  assert(base && sheetImage);
  size_t width = CGImageGetWidth(base) * 2, height = CGImageGetHeight(base) * 2;
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space,
      (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(space);
  assert(context);
  CGContextDrawImage(context, CGRectMake(0, 0, width, height), base);
  CGContextSetRGBFillColor(context, 0, 0, 0, 0.45);
  CGContextFillRect(context, CGRectMake(0, 0, width, height));
  CGFloat sheetWidth = CGImageGetWidth(sheetImage), sheetHeight = CGImageGetHeight(sheetImage);
  CGContextDrawImage(context, CGRectMake((width - sheetWidth) / 2, (height - sheetHeight) / 2,
                                         sheetWidth, sheetHeight), sheetImage);
  CGImageRef composed = CGBitmapContextCreateImage(context);
  NSURL *url = [NSURL fileURLWithPath:[previews stringByAppendingPathComponent:name]];
  CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
      CFSTR("public.png"), 1, NULL);
  assert(composed && destination);
  CGImageDestinationAddImage(destination, composed, NULL);
  assert(CGImageDestinationFinalize(destination));
  CFRelease(destination);
  CGImageRelease(composed);
  CGContextRelease(context);
}

static void verify_retranscription_and_menu(AscoltoSettingsWindow *mainWindow,
                                            AscoltoCallsViewController *calls,
                                            NSString *previews, int64_t session,
                                            int64_t filesSession, const char *directory,
                                            ascolto_local_models_t *models) {
  NSWindow *window = mainWindow.window;
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [window.appearance performAsCurrentDrawingAppearance:^{
    [window setContentSize:NSMakeSize(1080, 720)];
    [mainWindow layoutSharedWindow];
    [window.contentView layoutSubtreeIfNeeded];
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    NSView *detail = [calls valueForKey:@"detailContainer"];
    click_tab(detail, @"detailTabActivity");
    pump_run_loop(0.2);

    /* The overflow menu is on every tab, immediately left of the folder
     * action, with a tooltip, an accessibility label and its caption. */
    NSButton *more = (NSButton *)view_with_identifier(detail, @"detailMore");
    assert(more && more.toolTip.length && more.accessibilityLabel.length);
    assert([more.accessibilityLabel isEqualToString:@"Altre azioni"]);
    assert(more.menu && more.menu.itemArray.count == 1);
    NSMenuItem *copyItem = more.menu.itemArray.firstObject;
    assert([copyItem.attributedTitle.string containsString:@"Copia diagnostica"]);
    assert([copyItem.attributedTitle.string containsString:@"Senza audio né testo della call"]);
    NSButton *reveal = (NSButton *)view_with_identifier(detail, @"detailShowInFinder");
    assert(reveal && NSMinX(reveal.frame) > 0);
    /* Rendering rebuilds the header, so take the live button for the preview. */
    NSButton *liveMore = (NSButton *)view_with_identifier(detail, @"detailMore");
    write_menu_preview(liveMore.menu, liveMore, @"call-detail-more-menu.png", previews);

    /* Copy from Riassunto, Trascrizione and Attività. The confirmation sits
     * near the button and removes itself. */
    const char *tabs[] = {"detailTabSummary", "detailTabTranscript", "detailTabActivity"};
    for (int index = 0; index < 3; index++) {
      click_tab(detail, @(tabs[index]));
      pump_run_loop(0.1);
      [NSPasteboard.generalPasteboard clearContents];
      copy_diagnostics_from_menu(detail);
      NSString *copied = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
      assert([copied containsString:@"Ascolto call diagnostics"]);
      assert([copied containsString:@"Session: "]);
      assert([copied containsString:@"Language: en"]);
      assert([copied containsString:@"Turns: 5"]);
      assert(![copied containsString:@"Design review"]);
      assert(![copied containsString:@"We should ship the beta"]);
      assert(![copied containsString:@".m4a"]);
      NSView *confirmation = view_with_identifier(detail, @"diagnosticsCopied");
      assert(confirmation && view_has_text(confirmation, @"Diagnostica copiata"));
      if (index == 0)
        write_detail_preview(mainWindow, window, @"call-detail-diagnostics-copied.png", previews);
    }
    pump_run_loop(3.4);
    assert(!view_with_identifier(detail, @"diagnosticsCopied"));

    /* Activity has no copy button and no footnote: both moved to the menu. */
    assert(!view_with_identifier(detail, @"copyDiagnostics"));
    assert(!view_has_text(detail, @"La diagnostica non contiene audio né testo della call."));

    /* The completed call offers the local choice. */
    NSButton *transcribe = (NSButton *)view_with_identifier(detail, @"retranscribeCall");
    assert(transcribe && [transcribe.title isEqualToString:@"Ritrascrivi sul Mac"]);
    AscoltoCallRecord *record = [calls valueForKey:@"selected"];
    NSString *transcriptPath = record.transcriptPath;
    NSString *before = [NSString stringWithContentsOfFile:transcriptPath encoding:NSUTF8StringEncoding error:NULL];
    assert(before.length > 0);
    NSString *audioPath = ((AscoltoCallDetail *)[calls valueForKey:@"detail"]).artifacts[@"audio_m4a"];
    NSData *audioBefore = [NSData dataWithContentsOfFile:audioPath];
    assert(audioBefore.length > 0);
    ascolto_local_models_snapshot_t beforeModels = {0};
    ascolto_local_models_snapshot(models, &beforeModels);
    /* The sheet groups the two Nemotron packages, as the design does. The
     * catalog is the only substitute: the real enqueue still decodes the
     * saved audio and commits a version. */
    ascolto_local_models_snapshot_t catalog = {0};
    snprintf(catalog.selected, sizeof(catalog.selected), "whistle");
    snprintf(catalog.models[0].id, sizeof(catalog.models[0].id), "whistle");
    snprintf(catalog.models[0].name, sizeof(catalog.models[0].name), "Whistle");
    catalog.models[0].state = ASCOLTO_MODEL_INCLUDED;
    snprintf(catalog.models[4].id, sizeof(catalog.models[4].id), "nemotron-3.5-q8");
    snprintf(catalog.models[4].name, sizeof(catalog.models[4].name), "Nemotron 3.5 Transcribe Q8_0");
    catalog.models[4].state = ASCOLTO_MODEL_READY;
    snprintf(catalog.models[5].id, sizeof(catalog.models[5].id), "nemotron-3.5-bf16-ssd");
    snprintf(catalog.models[5].name, sizeof(catalog.models[5].name), "Nemotron 3.5 Transcribe BF16 SSD");
    catalog.models[5].state = ASCOLTO_MODEL_MISSING;
    calls.localModelsFixture = [NSData dataWithBytes:&catalog length:sizeof(catalog)];
    [transcribe performClick:nil];
    pump_run_loop(0.3);
    NSPanel *sheet = [calls valueForKey:@"retranscriptionSheet"];
    assert(sheet && sheet.sheetParent == window);
    assert(sheet.identifier && [sheet.identifier isEqual:@"retranscriptionSheet"]);
    NSPopUpButton *modelPopup = (NSPopUpButton *)view_with_identifier(sheet.contentView, @"retranscribeModel");
    NSView *precision = (NSView *)view_with_identifier(sheet.contentView, @"retranscribePrecision");
    NSButton *precision8 = (NSButton *)view_with_identifier(sheet.contentView, @"retranscribePrecision:8");
    NSButton *precision16 = (NSButton *)view_with_identifier(sheet.contentView, @"retranscribePrecision:16");
    NSPopUpButton *languagePopup = (NSPopUpButton *)view_with_identifier(sheet.contentView, @"retranscribeLanguage");
    NSButton *confirm = (NSButton *)view_with_identifier(sheet.contentView, @"retranscribeConfirm");
    NSButton *cancel = (NSButton *)view_with_identifier(sheet.contentView, @"retranscribeCancel");
    NSButton *manage = (NSButton *)view_with_identifier(sheet.contentView, @"retranscribeManage");
    assert(modelPopup && precision && precision8 && precision16 && languagePopup && confirm && cancel && manage);
    assert([modelPopup.itemArray.firstObject.title isEqualToString:@"Whistle"]);
    assert(precision.hidden);
    assert([languagePopup.selectedItem.representedObject isEqual:@"en"]);
    NSMenuItem *nemotronItem = nil;
    for (NSMenuItem *item in modelPopup.itemArray)
      if ([item.title isEqualToString:@"Nemotron 3.5 Transcribe"]) nemotronItem = item;
    assert(nemotronItem);
    [modelPopup selectItem:nemotronItem];
    [NSApp sendAction:modelPopup.action to:modelPopup.target from:modelPopup];
    assert(!precision.hidden && precision8.enabled && !precision16.enabled);
    assert([[precision8 valueForKey:@"segmentSelected"] boolValue]);
    assert(![[precision16 valueForKey:@"segmentSelected"] boolValue]);
    assert([nemotronItem.representedObject isEqual:@"nemotron-3.5-q8"]);
    [precision8 performClick:nil];
    assert([nemotronItem.representedObject isEqual:@"nemotron-3.5-q8"]);
    assert(view_contains_text(sheet.contentView, @"Ritrascrivi sul Mac"));
    assert(view_contains_text(sheet.contentView, @"La nuova trascrizione si aggiunge alla coda."));
    assert(view_contains_text(sheet.contentView, @"Gestisci modelli"));
    assert([precision8.title isEqual:@"8 bit"] && [precision16.title isEqual:@"16 bit"]);
    write_sheet_preview(mainWindow, sheet, @"call-detail-retranscription.png", previews);

    [confirm performClick:nil];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    sqlite3 *db = open_database(directory);
    int64_t version = 0, job = 0;
    while (deadline.timeIntervalSinceNow > 0) {
      pump_run_loop(0.05);
      sqlite3_stmt *statement = NULL;
      if (sqlite3_prepare_v2(db,
          "SELECT v.id,j.id,j.state,j.model_id,j.language FROM sessions v "
          "JOIN native_transcription_jobs j ON j.session_id=v.id "
          "WHERE json_extract(v.metadata_json,'$.native_transcription_source_session')=?1 "
          "ORDER BY v.id DESC LIMIT 1", -1, &statement, NULL) != SQLITE_OK) continue;
      sqlite3_bind_int64(statement, 1, session);
      version = 0;
      job = 0;
      if (sqlite3_step(statement) == SQLITE_ROW) {
        version = sqlite3_column_int64(statement, 0);
        job = sqlite3_column_int64(statement, 1);
        const unsigned char *state = sqlite3_column_text(statement, 2);
        const unsigned char *model = sqlite3_column_text(statement, 3);
        const unsigned char *language = sqlite3_column_text(statement, 4);
        if (state && model && language && !strcmp((const char *)state, "queued") &&
            !strcmp((const char *)model, "nemotron-3.5-q8") && !strcmp((const char *)language, "en")) {
          sqlite3_finalize(statement);
          break;
        }
      }
      sqlite3_finalize(statement);
    }
    assert(version > 0 && version != session && job > 0);
    /* The queued version is a separate session: the original transcript and
     * audio are still there, unchanged, and the saved model did not move. */
    NSString *after = [NSString stringWithContentsOfFile:transcriptPath encoding:NSUTF8StringEncoding error:NULL];
    assert([before isEqualToString:after]);
    assert([[NSData dataWithContentsOfFile:audioPath] isEqualToData:audioBefore]);
    ascolto_local_models_snapshot_t afterModels = {0};
    ascolto_local_models_snapshot(models, &afterModels);
    assert(!strcmp(beforeModels.selected, afterModels.selected));
    assert(sheet.sheetParent == nil);
    pump_run_loop(0.8);
    assert(!view_with_identifier(detail, @"retranscribeCall"));
    assert(view_has_text(detail, @"In coda"));
    assert(view_has_text(detail, @"Nemotron 3.5 Transcribe · la trascrizione precedente resta"));
    write_detail_preview(mainWindow, window, @"call-detail-activity-queued.png", previews);

    /* Running versions say "In corso" with the model and no action too. */
    sqlite3_stmt *running = NULL;
    assert(sqlite3_prepare_v2(db,
        "UPDATE native_transcription_jobs SET state='running',owner='fixture-worker',finished_at_ms=NULL WHERE id=?1",
        -1, &running, NULL) == SQLITE_OK);
    sqlite3_bind_int64(running, 1, job);
    assert(sqlite3_step(running) == SQLITE_DONE);
    sqlite3_finalize(running);
    [calls loadDetailFor:[calls valueForKey:@"selected"]];
    pump_run_loop(0.6);
    assert(view_has_text(detail, @"In corso"));
    assert(view_has_text(detail, @"Nemotron 3.5 Transcribe · la trascrizione precedente resta"));
    assert(!view_with_identifier(detail, @"retranscribeCall"));

    /* A failed version keeps the previous transcript and offers the same
     * choice again. */
    sqlite3_stmt *update = NULL;
    assert(sqlite3_prepare_v2(db,
        "UPDATE native_transcription_jobs SET state='failed',owner=NULL,"
        "finished_at_ms=queued_at_ms+1000,error_code='decode_failed' WHERE id=?1",
        -1, &update, NULL) == SQLITE_OK);
    sqlite3_bind_int64(update, 1, job);
    assert(sqlite3_step(update) == SQLITE_DONE);
    sqlite3_finalize(update);
    sqlite3_close(db);
    [calls loadDetailFor:[calls valueForKey:@"selected"]];
    pump_run_loop(0.8);
    assert(view_has_text(detail, @"Non riuscita"));
    assert(view_has_text(detail, @"Audio non preparato. La trascrizione precedente è conservata."));
    NSButton *retry = (NSButton *)view_with_identifier(detail, @"retranscribeCall");
    assert(retry && [retry.title isEqualToString:@"Riprova"]);
    write_detail_preview(mainWindow, window, @"call-detail-activity-failed.png", previews);
    [retry performClick:nil];
    pump_run_loop(0.3);
    NSPanel *again = [calls valueForKey:@"retranscriptionSheet"];
    assert(again && again.sheetParent == window);
    NSButton *againCancel = (NSButton *)view_with_identifier(again.contentView, @"retranscribeCancel");
    assert(againCancel);
    [againCancel performClick:nil];
    pump_run_loop(0.2);
    assert([calls valueForKey:@"retranscriptionSheet"] == nil);
    assert(view_has_text(detail, @"Audio non preparato. La trascrizione precedente è conservata."));

    /* Gestisci modelli closes the sheet and opens Settings > Transcription in
     * the same window. */
    [retry performClick:nil];
    pump_run_loop(0.3);
    again = [calls valueForKey:@"retranscriptionSheet"];
    assert(again);
    NSButton *againManage = (NSButton *)view_with_identifier(again.contentView, @"retranscribeManage");
    assert(againManage);
    [againManage performClick:nil];
    pump_run_loop(0.6);
    assert([calls valueForKey:@"retranscriptionSheet"] == nil);
    assert([[mainWindow valueForKey:@"category"] isEqual:@"Transcription"]);
    assert(mainWindow.window == window);

    /* A call without kept audio has no re-transcription action at all. */
    [mainWindow showCalls];
    pump_run_loop(0.6);
    [calls reload];
    pump_run_loop(0.6);
    AscoltoCallRecord *fileRecord = nil;
    for (AscoltoCallRecord *candidate in [calls valueForKey:@"calls"])
      if (candidate.sessionID == filesSession) fileRecord = candidate;
    assert(fileRecord);
    [calls selectCall:fileRecord];
    pump_run_loop(0.6);
    detail = [calls valueForKey:@"detailContainer"];
    click_tab(detail, @"detailTabActivity");
    pump_run_loop(0.2);
    assert(!view_with_identifier(detail, @"retranscribeCall"));
    calls.localModelsFixture = nil;

    /* Recovery from Advanced > Activity lands on the same sheet even when the
     * Call page is not in the window, and never resends the recap request. */
    [mainWindow showActivity];
    /* The Activity page owns the window; keep it key, as a real click would. */
    [window makeKeyAndOrderFront:nil];
    pump_run_loop(0.6);
    [mainWindow stopActivityRefresh];
    AscoltoActivityViewController *activity = [mainWindow valueForKey:@"activity"];
    NSDictionary *failedTranscription = @{@"id": @3, @"task": @"transcription", @"phase": @"final",
        @"attempt": @1, @"status": @"failed", @"provider": @"openrouter", @"model": @"fixture/stt",
        @"error_code": @"network_error", @"queued_at_ms": @1000, @"started_at_ms": @2000,
        @"finished_at_ms": @3000, @"progress_events": @[]};
    NSDictionary *failedCall = @{@"id": @(session), @"title": @"Design review", @"label": @"Design review",
        @"started_at_ms": @1000, @"state": @"completed", @"status": @"needs_attention",
        @"turn_count": @5, @"needs_attention": @YES, @"operations": @[], @"attempts": @[failedTranscription],
        @"retry_request": @{@"action": @"recap", @"session_id": @(session)},
        @"local_transcription": @{@"can_retranscribe": @YES, @"language": @"it", @"versions": @[]}};
    [activity setValue:@{@"summary": @{@"total_calls": @1, @"needs_attention": @1, @"running": @0},
                         @"calls": @[failedCall]} forKey:@"snapshot"];
    [activity render];
    [window.contentView layoutSubtreeIfNeeded];
    NSButton *activityRetry = (NSButton *)view_with_identifier(activity.view, @"activityRetranscribe");
    assert(activityRetry && [activityRetry.title isEqualToString:@"Riprova"]);
    [activityRetry performClick:nil];
    pump_run_loop(0.4);
    NSPanel *handoff = [calls valueForKey:@"retranscriptionSheet"];
    assert(handoff && handoff.sheetParent == window);
    NSPopUpButton *handoffLanguage = (NSPopUpButton *)view_with_identifier(handoff.contentView, @"retranscribeLanguage");
    assert([handoffLanguage.selectedItem.representedObject isEqual:@"it"]);
    NSButton *handoffCancel = (NSButton *)view_with_identifier(handoff.contentView, @"retranscribeCancel");
    [handoffCancel performClick:nil];
    pump_run_loop(0.2);
    assert([calls valueForKey:@"retranscriptionSheet"] == nil);
  }];
}

/* Ticket 14: the speaker name is the rename affordance. It suggests the
 * calendar's attendees, keeps one colour per speaker and turns a name another
 * speaker already shows into a merge that keeps every utterance. */
static NSButton *speaker_button(NSView *detail, NSString *label) {
  return (NSButton *)view_with_identifier(detail,
      [@"turnSpeaker:" stringByAppendingString:label]);
}

static void type_speaker_name(AscoltoCallsViewController *calls, NSWindow *window,
                              NSString *text) {
  NSView *detail = [calls valueForKey:@"detailContainer"];
  NSTextField *field = (NSTextField *)view_with_identifier(detail, @"speakerRenameField");
  assert(field && field.isEditable);
  [window makeFirstResponder:field];
  NSTextView *editor = (NSTextView *)field.currentEditor;
  assert(editor);
  [editor selectAll:nil];
  [editor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
}

static void press_speaker_key(AscoltoCallsViewController *calls, NSWindow *window,
                              NSString *characters, unsigned short keyCode) {
  NSView *detail = [calls valueForKey:@"detailContainer"];
  NSTextField *field = (NSTextField *)view_with_identifier(detail, @"speakerRenameField");
  assert(field);
  [window makeFirstResponder:field];
  NSTextView *editor = (NSTextView *)field.currentEditor;
  assert(editor);
  NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                             modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                              windowNumber:window.windowNumber context:nil
                               characters:characters charactersIgnoringModifiers:characters
                                 isARepeat:NO keyCode:keyCode];
  [editor keyDown:event];
}

static int speaker_label_rows(const char *directory, int64_t session, NSString *label) {
  sqlite3 *db = open_database(directory);
  /* The rename runs on the archive's writer thread; wait, as the app does. */
  sqlite3_busy_timeout(db, 2000);
  char query[320];
  snprintf(query, sizeof(query),
           "SELECT count(*) FROM speakers WHERE session_id=%lld AND label='%s'",
           (long long)session, label.UTF8String);
  int rows = scalar(db, query);
  sqlite3_close(db);
  return rows;
}

static int speaker_utterance_rows(const char *directory, int64_t session,
                                  NSString *label) {
  sqlite3 *db = open_database(directory);
  sqlite3_busy_timeout(db, 2000);
  char query[420];
  snprintf(query, sizeof(query),
           "SELECT count(*) FROM utterances u JOIN speakers sp ON sp.id=u.speaker_id"
           " WHERE u.session_id=%lld AND sp.label='%s'",
           (long long)session, label.UTF8String);
  int rows = scalar(db, query);
  sqlite3_close(db);
  return rows;
}

static void wait_for_speaker_rows(const char *directory, int64_t session,
                                  NSString *label, int expected) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (speaker_label_rows(directory, session, label) != expected &&
         deadline.timeIntervalSinceNow > 0)
    pump_run_loop(0.05);
  assert(speaker_label_rows(directory, session, label) == expected);
}

/* The row's click recognizer must leave the speaker name its own click: a
 * pointer would otherwise seek, play and close the editor the button opened.
 * Ask the recognizer's delegate about an event over the name and over the
 * words, as AppKit does before it recognizes. */
static BOOL row_recognizer_attempts(AscoltoCallsViewController *calls, NSWindow *window,
                                    NSView *target) {
  NSView *row = target;
  while (row && ![row isKindOfClass:NSClassFromString(@"AscoltoTurnView")]) row = row.superview;
  assert(row && row.gestureRecognizers.count >= 1);
  NSGestureRecognizer *recognizer = row.gestureRecognizers.firstObject;
  assert(recognizer.delegate == (id)calls);
  NSPoint point = [target convertPoint:NSMakePoint(NSMidX(target.bounds), NSMidY(target.bounds)) toView:nil];
  NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:point
                                modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                 windowNumber:window.windowNumber context:nil eventNumber:1
                                   clickCount:1 pressure:1];
  return [recognizer.delegate gestureRecognizer:recognizer shouldAttemptToRecognizeWithEvent:down];
}

static void verify_speaker_rename(AscoltoSettingsWindow *mainWindow,
                                  AscoltoCallsViewController *calls, NSString *previews,
                                  const char *directory, int64_t session) {
  NSWindow *window = mainWindow.window;
  [mainWindow showCalls];
  pump_run_loop(0.5);
  /* An earlier check may have left a call open; the list is where a click
   * starts. */
  if ([calls valueForKey:@"selected"]) [calls performSelector:@selector(back:) withObject:nil];
  [calls reload];
  pump_run_loop(0.6);
  open_detail_card(calls, session);
  pump_run_loop(0.6);
  NSView *detail = [calls valueForKey:@"detailContainer"];
  click_tab(detail, @"detailTabTranscript");
  pump_run_loop(0.2);

  /* The board: the clicked name becomes a field, the calendar's attendees are
   * one-click suggestions and the hint says the name covers the whole call. */
  NSButton *speaker = speaker_button(detail, @"SPEAKER_1");
  assert(speaker && speaker.toolTip.length && speaker.accessibilityLabel.length);
  assert(!row_recognizer_attempts(calls, window, speaker));
  NSView *row = speaker;
  while (row && ![row isKindOfClass:NSClassFromString(@"AscoltoTurnView")]) row = row.superview;
  NSTextField *words = nil;
  for (NSView *view in row.subviews)
    if ([view isKindOfClass:NSTextField.class] && [(NSTextField *)view stringValue].length > 12) words = (NSTextField *)view;
  assert(words && row_recognizer_attempts(calls, window, words));
  [speaker performClick:nil];
  pump_run_loop(0.1);
  NSTextField *field = (NSTextField *)view_with_identifier(detail, @"speakerRenameField");
  assert(field && [field.stringValue isEqual:@"Parlante 1"]);
  assert(view_has_text(detail, @"Dal calendario"));
  assert(view_has_text(detail, @"Vale per tutta la call · Invio per salvare"));
  assert(view_with_identifier(detail, @"speakerSuggestion:Luca"));
  assert(view_with_identifier(detail, @"speakerSuggestion:Sara"));
  assert(view_with_identifier(detail, @"speakerSuggestion:Elena"));
  write_detail_preview(mainWindow, window, @"call-detail-speaker-rename.png", previews);

  /* Escape leaves the archive untouched. */
  press_speaker_key(calls, window, @"\x1b", 53);
  pump_run_loop(0.2);
  assert(!view_with_identifier(detail, @"speakerRenameField"));
  assert(view_has_text(detail, @"Parlante 1"));
  assert(speaker_label_rows(directory, session, @"SPEAKER_1") == 1);

  /* Rename for the whole call: both turns of the speaker and the details
   * column read the new name, with one shared colour. */
  [speaker_button(detail, @"SPEAKER_1") performClick:nil];
  pump_run_loop(0.1);
  type_speaker_name(calls, window, @"luca");
  press_speaker_key(calls, window, @"\r", 36);
  wait_for_speaker_rows(directory, session, @"luca", 1);
  pump_run_loop(.4);
  [speaker_button(detail, @"luca") performClick:nil];
  pump_run_loop(.1);
  type_speaker_name(calls, window, @"Luca");
  press_speaker_key(calls, window, @"\r", 36);
  wait_for_speaker_rows(directory, session, @"Luca", 1);
  assert(speaker_label_rows(directory, session, @"SPEAKER_1") == 0);
  pump_run_loop(0.6);
  assert(view_has_text(detail, @"Luca"));
  NSMutableArray<NSString *> *labels = [NSMutableArray array];
  NSMutableArray<NSString *> *colours = [NSMutableArray array];
  collect_avatars(detail, @"turnAvatar:", labels, colours);
  assert(([labels isEqual:@[@"Luca", @"ME", @"SPEAKER_2", @"SPEAKER_3", @"Luca"]]));
  assert([colours[0] isEqual:colours[4]]);
  NSMutableArray<NSString *> *columnLabels = [NSMutableArray array];
  NSMutableArray<NSString *> *columnColours = [NSMutableArray array];
  collect_avatars(detail, @"detailAvatar:", columnLabels, columnColours);
  assert(columnLabels.count == 4);
  assert([columnColours[[columnLabels indexOfObject:@"Luca"]] isEqual:colours[0]]);
  assert(speaker_utterance_rows(directory, session, @"Luca") == 2);
  /* A successful edit is visible on disk before a restart or recap. */
  {
    sqlite3 *db = open_database(directory);
    char query[200];
    snprintf(query, sizeof(query), "SELECT count(*) FROM export_outbox WHERE session_id=%lld",
             (long long)session);
    assert(scalar(db, query) == 0);
    sqlite3_stmt *files;
    assert(sqlite3_prepare_v2(db, "SELECT path FROM artifacts WHERE session_id=?1 "
                                  "AND kind IN ('transcript_md','transcript_jsonl')",
                              -1, &files, NULL) == SQLITE_OK);
    sqlite3_bind_int64(files, 1, session);
    int checked = 0;
    while (sqlite3_step(files) == SQLITE_ROW) {
      NSString *path = @((const char *)sqlite3_column_text(files, 0));
      NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
      assert([content containsString:@"Luca"] && ![content containsString:@"SPEAKER_1"]);
      checked++;
    }
    assert(checked == 2);
    sqlite3_finalize(files);
    sqlite3_close(db);
  }

  /* Giving the speaker another's name merges them: three speakers remain, all
   * five turns stay, and both rows use the kept speaker's colour. */
  [speaker_button(detail, @"Luca") performClick:nil];
  pump_run_loop(0.1);
  field = (NSTextField *)view_with_identifier(detail, @"speakerRenameField");
  assert(field && [field.stringValue isEqual:@"Luca"]);
  type_speaker_name(calls, window, @"Parlante 2");
  press_speaker_key(calls, window, @"\r", 36);
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (speaker_label_rows(directory, session, @"Luca") != 0 && deadline.timeIntervalSinceNow > 0)
    pump_run_loop(0.05);
  assert(speaker_label_rows(directory, session, @"Luca") == 0);
  assert(speaker_label_rows(directory, session, @"SPEAKER_2") == 1);
  assert(speaker_utterance_rows(directory, session, @"SPEAKER_2") == 3);
  {
    sqlite3 *db = open_database(directory);
    sqlite3_busy_timeout(db, 2000);
    char query[200];
    snprintf(query, sizeof(query), "SELECT count(*) FROM utterances WHERE session_id=%lld",
             (long long)session);
    assert(scalar(db, query) == 5);
    snprintf(query, sizeof(query), "SELECT count(*) FROM speakers WHERE session_id=%lld",
             (long long)session);
    assert(scalar(db, query) == 3);
    sqlite3_close(db);
  }
  pump_run_loop(0.8);
  [labels removeAllObjects];
  [colours removeAllObjects];
  collect_avatars(detail, @"turnAvatar:", labels, colours);
  assert(([labels isEqual:@[@"SPEAKER_2", @"ME", @"SPEAKER_2", @"SPEAKER_3", @"SPEAKER_2"]]));
  assert([colours[0] isEqual:colours[2]] && [colours[0] isEqual:colours[4]]);
  assert(view_has_text(detail, @"3 partecipanti"));
  for (NSString *text in @[@"We should ship the beta next week.",
                           @"I need to test the rollback first.",
                           @"Let's make a decision by Friday.",
                           @"I can send the client demo on Tuesday.",
                           @"Great, let's lock that in."])
    assert(view_has_text(detail, text));
  [columnLabels removeAllObjects];
  [columnColours removeAllObjects];
  collect_avatars(detail, @"detailAvatar:", columnLabels, columnColours);
  assert(([columnLabels isEqual:@[@"ME", @"SPEAKER_2", @"SPEAKER_3"]]));
  assert([columnColours[1] isEqual:colours[0]]);
  write_detail_preview(mainWindow, window, @"call-detail-speaker-merged.png", previews);

  /* A calendar suggestion fills the field; Return then saves it. */
  [speaker_button(detail, @"SPEAKER_3") performClick:nil];
  pump_run_loop(0.1);
  NSButton *suggested = (NSButton *)view_with_identifier(detail, @"speakerSuggestion:Sara");
  assert(suggested);
  [suggested performClick:nil];
  pump_run_loop(0.1);
  field = (NSTextField *)view_with_identifier(detail, @"speakerRenameField");
  assert(field && [field.stringValue isEqual:@"Sara"]);
  press_speaker_key(calls, window, @"\r", 36);
  wait_for_speaker_rows(directory, session, @"Sara", 1);
  assert(speaker_label_rows(directory, session, @"SPEAKER_3") == 0);
  pump_run_loop(0.6);
  assert(view_has_text(detail, @"Sara"));

  /* The Details column's participants open the same editor, so a speaker can
   * be named without first finding one of their turns. */
  NSButton *participant = (NSButton *)view_with_identifier(detail, @"participantSpeaker:SPEAKER_2");
  assert(participant && participant.toolTip.length && participant.accessibilityLabel.length);
  [participant performClick:nil];
  pump_run_loop(0.1);
  field = (NSTextField *)view_with_identifier(detail, @"speakerRenameField");
  assert(field && [field.stringValue isEqual:@"Parlante 2"]);
  assert(view_with_identifier(detail, @"speakerSuggestion:Elena"));
  write_detail_preview(mainWindow, window, @"call-detail-participant-rename.png", previews);
  type_speaker_name(calls, window, @"Elena");
  press_speaker_key(calls, window, @"\r", 36);
  wait_for_speaker_rows(directory, session, @"Elena", 1);
  assert(speaker_label_rows(directory, session, @"SPEAKER_2") == 0);
  assert(speaker_utterance_rows(directory, session, @"Elena") == 3);
  pump_run_loop(0.6);
  assert(view_with_identifier(detail, @"participantSpeaker:Elena"));
  assert(speaker_button(detail, @"Elena"));

  /* The archive is the only source: closing and reopening the call, and a
   * fresh history read, both see the merged speakers and all five turns.
   * Back is a real click: it sits where the transparent title bar is, and a
   * pointer must reach it, with a target at least as tall as a toolbar button. */
  NSButton *back = (NSButton *)view_with_identifier(detail, @"detailBack");
  assert(back && NSHeight(back.frame) >= 28 && NSWidth(back.frame) >= 72);
  NSPoint backPoint = [back convertPoint:NSMakePoint(NSMidX(back.bounds), NSMidY(back.bounds)) toView:nil];
  NSView *backHit = [window.contentView.superview hitTest:backPoint];
  assert(backHit == back);
  [back performClick:nil];
  pump_run_loop(0.4);
  open_detail_card(calls, session);
  pump_run_loop(0.6);
  click_tab(detail, @"detailTabTranscript");
  pump_run_loop(0.2);
  assert(!view_has_text(detail, @"Parlante 1"));
  assert(!view_has_text(detail, @"Parlante 3"));
  assert(!view_has_text(detail, @"Luca"));
  [labels removeAllObjects];
  [colours removeAllObjects];
  collect_avatars(detail, @"turnAvatar:", labels, colours);
  assert(([labels isEqual:@[@"Elena", @"ME", @"Elena", @"Sara", @"Elena"]]));
  assert([colours[0] isEqual:colours[2]] && [colours[0] isEqual:colours[4]]);
  assert(colours.count == 5);
  __block AscoltoCallDetail *persisted = nil;
  NSString *configPath = [@(directory) stringByAppendingPathComponent:@"config.json"];
  __block BOOL loaded = NO;
  AscoltoLoadCallDetail(configPath, session, ^(AscoltoCallDetail *result) {
    persisted = result;
    loaded = YES;
  });
  deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!loaded && deadline.timeIntervalSinceNow > 0) pump_run_loop(0.05);
  assert(loaded && persisted.turns.count == 5);
  assert(([persisted.speakerLabels isEqual:@[@"ME", @"Elena", @"Sara"]]));
  assert(([persisted.speakerChannels isEqual:@[@"SYS", @"SYS", @"SYS"]]));
  assert(([persisted.attendees isEqual:@[@"Luca", @"Sara", @"Elena"]]));
  [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
  pump_run_loop(0.3);
  /* The merged count reaches the call card as well. */
  assert([detail_card_for(calls, session).accessibilityValue containsString:@"3 partecipanti"]);
}

/* Ticket 15: cloud transcription of one chosen call. A verified OpenRouter
 * connection and one transcription model make the selection usable, as the
 * schema requires before the automatic switch may follow it. */
static void enable_cloud_transcription(const char *directory) {
  sqlite3 *db = open_database(directory);
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO ai_connections(provider_code,profile_code,auth_kind,credential_ref,verified_at_ms) "
      "VALUES('openrouter','default','api_key','fixture-cloud',?1)", -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, ascolto_db_now_ms());
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  int64_t connection = sqlite3_last_insert_rowid(db);
  assert(sqlite3_prepare_v2(db,
      "INSERT INTO model_catalog(connection_id,model_id,display_name,capabilities_json,server_order,available,refreshed_at_ms) "
      "VALUES(?1,'openai/whisper-1','Whisper 1','{}',0,1,?2)", -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, connection);
  sqlite3_bind_int64(statement, 2, ascolto_db_now_ms());
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  assert(sqlite3_prepare_v2(db,
      "UPDATE transcription_preferences SET connection_id=?1,model_id='openai/whisper-1',"
      "language='it',enabled=0,cloud_audio_opt_in=1 WHERE id=1", -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, connection);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  sqlite3_close(db);
}

static void remove_cloud_transcription(const char *directory) {
  sqlite3 *db = open_database(directory);
  sqlite3_stmt *statement = NULL;
  /* The cascade also clears the preference row through the model trigger. */
  assert(sqlite3_prepare_v2(db, "DELETE FROM ai_connections WHERE credential_ref='fixture-cloud'",
      -1, &statement, NULL) == SQLITE_OK);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  sqlite3_close(db);
}

static void set_cloud_consent(const char *directory, int enabled) {
  sqlite3 *db = open_database(directory);
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db, "UPDATE transcription_preferences SET cloud_audio_opt_in=?1 WHERE id=1",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int(statement, 1, enabled ? 1 : 0);
  assert(sqlite3_step(statement) == SQLITE_DONE);
  sqlite3_finalize(statement);
  sqlite3_close(db);
}

/* The files and artifact rows a finished cloud run really leaves behind, so the
 * detail can show the result on the same call without any upload. */
static void write_cloud_result(sqlite3 *db, int64_t session, NSString *folder) {
  NSString *history = [folder stringByAppendingPathComponent:@"Data/Transcription-history/job-1"];
  assert([NSFileManager.defaultManager createDirectoryAtPath:history withIntermediateDirectories:YES
                                                  attributes:nil error:NULL]);
  NSString *jsonl = [history stringByAppendingPathComponent:@"transcript.cloud.ai.jsonl"];
  NSString *markdown = [history stringByAppendingPathComponent:@"transcript.cloud.ai.md"];
  write_text(jsonl.fileSystemRepresentation,
      "{\"event\":\"utterance\",\"text\":\"Not a cloud record.\"}\n"
      "{\"event\":\"cloud_transcription\",\"scope\":\"full\",\"channel\":\"SYS\",\"speaker\":\"SPEAKER_1\",\"start_s\":2.0,\"end_s\":4.0,\"text\":\"Remotely transcribed opening.\",\"provider\":\"openrouter\",\"model\":\"openai/whisper-1\"}\n"
      "{\"event\":\"cloud_transcription\",\"scope\":\"full\",\"channel\":\"MIC\",\"speaker\":\"ME\",\"start_s\":5.0,\"end_s\":6.0,\"text\":\"\",\"provider\":\"openrouter\",\"model\":\"openai/whisper-1\"}\n");
  write_text(markdown.fileSystemRepresentation,
      "# Optional cloud transcription\n\n- [00:02–00:04] **SPEAKER_1**: Remotely transcribed opening.\n");
  insert_artifact(db, session, "cloud_jsonl", jsonl.fileSystemRepresentation, "ready");
  insert_artifact(db, session, "cloud_md", markdown.fileSystemRepresentation, "ready");
}

static NSString *session_folder(sqlite3 *db, int64_t session) {
  sqlite3_stmt *statement = NULL;
  NSString *path = nil;
  assert(sqlite3_prepare_v2(db, "SELECT path FROM artifacts WHERE session_id=?1 AND kind='audio_m4a'",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  if (sqlite3_step(statement) == SQLITE_ROW) {
    const unsigned char *text = sqlite3_column_text(statement, 0);
    if (text) path = @((const char *)text).stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
  }
  sqlite3_finalize(statement);
  return path;
}



static void verify_cloud_retranscription(AscoltoSettingsWindow *mainWindow,
                                         AscoltoCallsViewController *calls,
                                         NSString *previews, const char *directory,
                                         int64_t session, int64_t noAudioSession,
                                         int64_t translatedSession) {
  NSWindow *window = mainWindow.window;
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [window.appearance performAsCurrentDrawingAppearance:^{
    [window setContentSize:NSMakeSize(1080, 720)];
    NSView *detail = [calls valueForKey:@"detailContainer"];
    NSView *content = window.contentView;
    sqlite3 *db = open_database(directory);
    int sessionsBefore = count_rows(db, @"SELECT count(*) FROM sessions");
    int jobsBefore = count_rows(db, @"SELECT count(*) FROM recap_jobs");
    int cloudBefore = count_rows(db, @"SELECT count(*) FROM artifacts WHERE kind IN ('cloud_md','cloud_jsonl')");
    NSString *folder = session_folder(db, session);
    assert(detail && folder && content);
    sqlite3_close(db);

    if ([calls valueForKey:@"selected"]) [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    NSUInteger cardsBefore = call_cards(calls).count;
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    /* Not configured: the action is absent, not disabled with a warning. */
    assert(!view_with_identifier(detail, @"cloudRetranscribe"));

    enable_cloud_transcription(directory);
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    NSButton *cloud = (NSButton *)view_with_identifier(detail, @"cloudRetranscribe");
    assert(cloud && [cloud.title isEqual:@"Ritrascrivi nel cloud"]);
    assert(cloud.toolTip.length && cloud.accessibilityLabel.length);
    write_detail_preview(mainWindow, window, @"call-detail-transcript-cloud.png", previews);

    /* A translated call keeps its selector on the same row, as the board draws
     * it, with the cloud action beside it. */
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    open_detail_card(calls, translatedSession);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    assert(view_with_identifier(detail, @"translationMode:1"));
    assert(view_with_identifier(detail, @"cloudRetranscribe"));
    write_detail_preview(mainWindow, window, @"call-detail-transcript-cloud-translated.png", previews);
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    cloud = (NSButton *)view_with_identifier(detail, @"cloudRetranscribe");
    assert(cloud);

    /* The confirmation says what is sent, to whom and with which model. */
    [cloud performClick:nil];
    pump_run_loop(0.2);
    NSView *veil = view_with_identifier(content, @"cloudConfirmation");
    assert(veil);
    assert(view_has_text(veil, @"Trascrivere «Design review» nel cloud?"));
    assert(view_has_text(veil, @"L’audio salvato di questa call esce dal Mac."));
    assert(view_has_text(veil, @"Cosa"));
    assert(view_has_text(veil, @"Microfono e audio della call · 24 min"));
    assert(view_has_text(veil, @"A chi"));
    assert(view_has_text(veil, @"OpenRouter"));
    assert(view_has_text(veil, @"Modello"));
    assert(view_has_text(veil, @"openai/whisper-1"));
    NSButton *cancel = (NSButton *)view_with_identifier(veil, @"cloudCancel");
    NSButton *send = (NSButton *)view_with_identifier(veil, @"cloudConfirm");
    assert(cancel && [cancel.title isEqual:@"Annulla"]);
    assert(send && [send.title isEqual:@"Invia e trascrivi"]);
    /* The request carries what the dialog shows, not whatever Settings says when
       the worker runs: a selection changed afterwards is rejected upstream. */
    NSDictionary *request = [calls cloudTranscriptionRequest];
    assert([request[@"action"] isEqual:@"transcription"]);
    assert([request[@"session_id"] longLongValue] == session);
    assert([request[@"expected_provider"] isEqual:@"openrouter"]);
    assert([request[@"expected_model"] isEqual:@"openai/whisper-1"]);
    {
      sqlite3 *changed = open_database(directory);
      sqlite3_stmt *statement = NULL;
      assert(sqlite3_prepare_v2(changed,
          "UPDATE transcription_preferences SET model_id='other/model' WHERE id=1",
          -1, &statement, NULL) == SQLITE_OK);
      assert(sqlite3_step(statement) == SQLITE_DONE);
      sqlite3_finalize(statement);
      sqlite3_close(changed);
    }
    NSDictionary *unchanged = [calls cloudTranscriptionRequest];
    assert([unchanged[@"expected_model"] isEqual:@"openai/whisper-1"]);
    {
      sqlite3 *restored = open_database(directory);
      sqlite3_stmt *statement = NULL;
      assert(sqlite3_prepare_v2(restored,
          "UPDATE transcription_preferences SET model_id='openai/whisper-1' WHERE id=1",
          -1, &statement, NULL) == SQLITE_OK);
      assert(sqlite3_step(statement) == SQLITE_DONE);
      sqlite3_finalize(statement);
      sqlite3_close(restored);
    }
    write_window_preview(mainWindow, veil, @"call-detail-cloud-confirmation.png", previews);
    /* Nothing is sent before the confirmation is accepted: no job, no session,
     * no artifact and no upload history folder. */
    db = open_database(directory);
    assert(count_rows(db, @"SELECT count(*) FROM sessions") == sessionsBefore);
    assert(count_rows(db, @"SELECT count(*) FROM recap_jobs") == jobsBefore);
    assert(count_rows(db, @"SELECT count(*) FROM artifacts WHERE kind IN ('cloud_md','cloud_jsonl')") == cloudBefore);
    sqlite3_close(db);
    assert(![NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:@"Data/Transcription-history"]]);

    /* Annulla closes the confirmation and still sends nothing. */
    [cancel performClick:nil];
    pump_run_loop(0.1);
    assert(!view_with_identifier(content, @"cloudConfirmation"));
    /* A cancelled confirmation is spent: nothing to send. */
    assert([calls cloudTranscriptionRequest][@"expected_model"] == nil);
    db = open_database(directory);
    assert(count_rows(db, @"SELECT count(*) FROM sessions") == sessionsBefore);
    assert(count_rows(db, @"SELECT count(*) FROM recap_jobs") == jobsBefore);
    sqlite3_close(db);

    /* Withdrawing upload consent in Advanced removes the action again; the
     * automatic switch stays off throughout. */
    set_cloud_consent(directory, 0);
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    assert(!view_with_identifier(detail, @"cloudRetranscribe"));
    set_cloud_consent(directory, 1);
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    assert(view_with_identifier(detail, @"cloudRetranscribe"));

    /* Close the window while this confirmed upload is still queued. No provider
     * process may receive the request, and another call never shows its progress. */
    NSOperationQueue *providerQueue = [calls valueForKey:@"providerQueue"];
    providerQueue.suspended = YES;
    [(NSButton *)view_with_identifier(detail, @"cloudRetranscribe") performClick:nil];
    NSButton *confirmUpload = (NSButton *)view_with_identifier(content, @"cloudConfirm");
    assert(confirmUpload);
    [confirmUpload performClick:nil];
    NSOperation *pendingUpload = providerQueue.operations.firstObject;
    assert(pendingUpload && view_with_identifier(detail, @"cloudStatus"));
    [confirmUpload performClick:nil];
    assert(providerQueue.operationCount == 1);
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, noAudioSession);
    pump_run_loop(0.3);
    click_tab(detail, @"detailTabTranscript");
    assert(!view_with_identifier(detail, @"cloudStatus"));
    assert(view_has_text(detail, @"Audio non conservato"));
    [calls stopLoading];
    assert(pendingUpload.cancelled);
    providerQueue.suspended = NO;
    [pendingUpload waitUntilFinished];
    db = open_database(directory);
    assert(count_rows(db, @"SELECT count(*) FROM recap_jobs") == jobsBefore);
    sqlite3_close(db);
    [calls reload];
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    open_detail_card(calls, session);
    pump_run_loop(0.3);
    click_tab(detail, @"detailTabTranscript");
    assert(view_with_identifier(detail, @"cloudRetranscribe"));
    assert(!view_with_identifier(detail, @"cloudStatus"));

    /* A finished run attaches its files to this same call: the transcript shows
     * them under the canonical turns and the list keeps one card. */
    db = open_database(directory);
    write_cloud_result(db, session, folder);
    sqlite3_close(db);
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    open_detail_card(calls, session);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    AscoltoCallDetail *loaded = [calls valueForKey:@"detail"];
    assert(loaded.cloudTurns.count == 1 && [loaded.cloudResultModel isEqual:@"openai/whisper-1"]);
    assert(view_has_text(detail, @"Trascrizione cloud · openai/whisper-1"));
    assert(view_has_text(detail, @"Remotely transcribed opening."));
    assert(!view_has_text(detail, @"Not a cloud record."));
    assert(view_with_identifier(detail, @"cloudTurn:0"));
    /* The canonical transcript is still there, unchanged. */
    assert(view_has_text(detail, @"We should ship the beta next week."));
    /* Scroll to the result, which sits under the canonical turns. */
    [mainWindow layoutSharedWindow];
    [window.contentView layoutSubtreeIfNeeded];
    [calls.view layoutSubtreeIfNeeded];
    pump_run_loop(0.1);
    [calls.view layoutSubtreeIfNeeded];
    NSScrollView *transcript = [calls valueForKey:@"transcriptScroll"];
    assert(transcript && transcript.documentView);
    CGFloat bottom = MAX(0, NSHeight(transcript.documentView.frame) - NSHeight(transcript.contentView.bounds));
    [transcript.contentView scrollToPoint:NSMakePoint(0, bottom)];
    [transcript reflectScrolledClipView:transcript.contentView];
    pump_run_loop(0.2);
    write_detail_preview(mainWindow, window, @"call-detail-transcript-cloud-result.png", previews);

    db = open_database(directory);
    char query[256];
    assert(count_rows(db, @"SELECT count(*) FROM sessions") == sessionsBefore);
    snprintf(query, sizeof(query),
        "SELECT count(*) FROM artifacts WHERE session_id=%lld AND kind IN ('cloud_md','cloud_jsonl')",
        (long long)session);
    assert(count_rows(db, @(query)) == cloudBefore + 2);
    sqlite3_close(db);
    /* One call, one card: the cloud result is not a second call. */
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.3);
    assert(detail_card_for(calls, session));
    assert(call_cards(calls).count == cardsBefore);
    /* A call without kept audio never offers the action, even when cloud
     * transcription is configured. */
    open_detail_card(calls, noAudioSession);
    pump_run_loop(0.6);
    click_tab(detail, @"detailTabTranscript");
    assert(!view_with_identifier(detail, @"cloudRetranscribe"));
    assert(view_has_text(detail, @"Audio non conservato"));
    [(NSButton *)view_with_identifier(detail, @"detailBack") performClick:nil];
    pump_run_loop(0.2);
    remove_cloud_transcription(directory);
  }];
}

static void verify_import_folder(AscoltoSettingsWindow *mainWindow,
                                 AscoltoCallsViewController *calls,
                                 NSString *previews, const char *directory) {
  NSWindow *window = mainWindow.window;
  [window setContentSize:NSMakeSize(1080, 720)];
  [mainWindow layoutSharedWindow];
  [window.contentView layoutSubtreeIfNeeded];

  NSButton *importButton = (NSButton *)view_with_identifier(calls.view, @"importFolder");
  NSProgressIndicator *progress = (NSProgressIndicator *)view_with_identifier(calls.view, @"importFolderProgress");
  assert(importButton != nil && progress != nil);
  assert(importButton.action == NSSelectorFromString(@"importFolderPressed:"));
  assert([importButton.title isEqualToString:@"Importa cartella…"]);
  assert(importButton.enabled && progress.hidden);

  __block NSString *capturedFolder = nil;
  __block NSString *capturedConfig = nil;
  __block void (^pendingCompletion)(NSDictionary *, NSString *) = nil;
  calls.importFolderHandler = ^(NSString *folderPath, NSString *configPath,
                                void (^completion)(NSDictionary *, NSString *)) {
    capturedFolder = [folderPath copy];
    capturedConfig = [configPath copy];
    pendingCompletion = [completion copy];
  };

  [calls importFolderAtPath:@"/tmp/mock-import-folder"];
  assert([capturedFolder isEqualToString:@"/tmp/mock-import-folder"]);
  assert(capturedConfig.length > 0);
  assert(!importButton.enabled && [importButton.title isEqualToString:@"Importazione…"]);
  assert(!progress.hidden);

  sqlite3 *db = open_database(directory);
  int64_t importedSession = insert_session(db, "Imported Folder Call", local_day_ms(0, 8, 15),
                                           local_day_ms(0, 8, 25), "{\"timestamp_source\":\"legacy_filename\"}");
  int64_t speaker = insert_speaker(db, importedSession, "ME");
  insert_utterance(db, importedSession, speaker, 0, 1500, "Imported call line");
  sqlite3_close(db);

  pendingCompletion(@{
    @"imported": @2,
    @"already_present": @1,
    @"failed": @[@{@"path": @"/tmp/mock-import-folder/2026-10-15_call.jsonl",
                   @"reason": @"changed since import; needs reconciliation"}]
  }, nil);
  pump_run_loop(0.5);

  assert(importButton.enabled && [importButton.title isEqualToString:@"Importa cartella…"]);
  assert(progress.hidden);
  assert(window.attachedSheet != nil);
  NSView *sheetView = window.attachedSheet.contentView;
  NSTextField *summary = (NSTextField *)view_with_identifier(sheetView, @"importSummaryMessage");
  NSTextView *details = (NSTextView *)view_with_identifier(sheetView, @"importFailedDetails");
  NSButton *close = (NSButton *)view_with_identifier(sheetView, @"importSummaryClose");
  assert(summary && [summary.stringValue isEqualToString:@"Importate: 2 · Già presenti: 1 · Non riuscite: 1"]);
  assert(details && [details.string containsString:@"/tmp/mock-import-folder/2026-10-15_call.jsonl"]);
  assert([details.string containsString:@"Modificato dopo l’importazione"]);
  assert(close != nil);

  BOOL sawImportedCard = NO;
  for (NSView *card in call_cards(calls)) {
    if (view_contains_text(card, @"Imported Folder Call")) { sawImportedCard = YES; break; }
  }
  assert(sawImportedCard);

  write_sheet_preview(mainWindow, window.attachedSheet, @"call-list-import-summary.png", previews);
  [close performClick:nil];
  pump_run_loop(0.1);
  assert(window.attachedSheet == nil);

  /* Verify English summary copy as well without spawning Python. */
  const char *prevLang = getenv("ASCOLTO_UI_LANGUAGE");
  setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
  [calls refreshSetup];
  assert([importButton.title isEqualToString:@"Import folder…"]);
  calls.importFolderHandler = ^(NSString *folderPath, NSString *configPath,
                                void (^completion)(NSDictionary *, NSString *)) {
    (void)folderPath; (void)configPath;
    completion(@{@"imported": @1, @"already_present": @2, @"failed": @[]}, nil);
  };
  [calls importFolderAtPath:@"/tmp/mock-import-en"];
  pump_run_loop(0.3);
  assert(window.attachedSheet != nil);
  summary = (NSTextField *)view_with_identifier(window.attachedSheet.contentView, @"importSummaryMessage");
  close = (NSButton *)view_with_identifier(window.attachedSheet.contentView, @"importSummaryClose");
  assert(summary && [summary.stringValue isEqualToString:@"Imported: 1 · Already present: 2 · Failed: 0"]);
  [close performClick:nil];
  pump_run_loop(0.1);
  assert(window.attachedSheet == nil);
  if (prevLang) setenv("ASCOLTO_UI_LANGUAGE", prevLang, 1);
  else setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
  [calls refreshSetup];
  calls.importFolderHandler = nil;
}

/* The panel is part of the agreed seam: the real app driven through its
 * floating window. Assertions cover what a user sees and the actions that
 * change the session or the settings window. */
static void verify_live_panel(AscoltoMenuController *controller,
                              ascolto_live_app_t *app, NSString *previews) {
  const char *previousLanguage = getenv("ASCOLTO_UI_LANGUAGE");
  char savedLanguage[16] = {0};
  if (previousLanguage)
    snprintf(savedLanguage, sizeof(savedLanguage), "%s", previousLanguage);
  setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
  /* Enable the surface while idle, then open it through the menu action. */
  ascolto_live_app_set_live_translation(app, true);
  [controller rebuildMenu];
  NSMenuItem *showPanel = find_action(controller.statusMenu, @selector(onShowLivePanel:));
  assert(showPanel && showPanel.enabled);
  app->state = ASCOLTO_STATE_RECORDING;
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  app->session_start_epoch_s = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 8.0;
  ascolto_live_app_publish_snapshot(app);

  /* Save user defaults for clean restoration */
  id prevTextSize = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelTextSize"];
  id prevHideOnShare = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelHideOnShare"];
  id prevStayOpen = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelStayOpen"];

  /* Defaults with no stored preference: Medium text size, hide on share ON, stay open OFF. */
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelTextSize"];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelHideOnShare"];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelStayOpen"];
  assert(NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);
  assert([NSApp sendAction:showPanel.action to:showPanel.target from:showPanel]);
  AscoltoLivePanel *live = [controller valueForKey:@"livePanel"];
  NSPanel *panel = live.panel;
  assert(panel.visible);
  assert(panel.sharingType == NSWindowSharingNone);
  assert(live.textSize == 16);
  /* The panel never takes focus by itself. */
  assert((panel.styleMask & NSWindowStyleMaskNonactivatingPanel) != 0);
  assert(panel.becomesKeyOnlyIfNeeded);
  assert(!panel.isKeyWindow && NSApp.keyWindow != panel);
  assert(NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);

  NSView *content = panel.contentView;
  /* Waiting state: waveform copy and no turns yet. */
  assert(view_has_text(content, @"In attesa che qualcuno parli"));
  assert(view_has_text(content, @"La traduzione compare qui, frase per frase."));
  NSTextField *state = (NSTextField *)view_with_identifier(content, @"liveState");
  assert(state && [state.stringValue containsString:@"In ascolto · 00:0"]);
  NSView *empty = [live valueForKey:@"emptyState"];
  assert(empty && !empty.hidden);
  /* Previews pin the design appearance instead of the host one. */
  panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  write_panel_preview(live, previews, @"waiting.png");

  /* Active: a few turns with the last one highlighted and still a draft, as in
   * the design, so the preview shows both colours. */
  for (int index = 0; index < 3; index++) {
    if (index == 2) append_draft_live_turn(app, index);
    else append_live_turn(app, index);
  }
  app->session_start_epoch_s = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 754.0;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(empty.hidden);
  state = (NSTextField *)view_with_identifier(content, @"liveState");
  assert(state && [state.stringValue containsString:@"In ascolto · 12:34"]);
  assert(view_has_text(content, @"Inglese → Italiano"));
  /* Speakers read Altri, never a generated label. */
  NSTextField *speaker = (NSTextField *)view_with_identifier(content, @"liveSpeaker");
  assert(speaker && [speaker.stringValue isEqual:@"Altri"]);
  assert(!view_has_text(content, @"SPEAKER"));
  /* Large translation over the small original. */
  NSTextField *primary = (NSTextField *)view_with_identifier(content, @"livePrimary");
  NSTextField *secondary = (NSTextField *)view_with_identifier(content, @"liveSecondary");
  assert(primary && [primary.stringValue isEqual:@"Frase italiana 0 sul rollback."]);
  assert(secondary && [secondary.stringValue isEqual:@"English sentence 0 about the rollback."]);
  assert(primary.font.pointSize == 16 && secondary.font.pointSize == 12);
  write_panel_preview(live, previews, @"active.png");

  /* The panel has its own dark appearance in the design. */
  panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  [panel.appearance performAsCurrentDrawingAppearance:^{
    write_panel_preview(live, previews, @"dark.png");
  }];
  panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

  /* Header size control grows the translation copy. */
  NSButton *size = (NSButton *)view_with_identifier(content, @"liveSize");
  assert(size && size.toolTip.length && size.accessibilityLabel.length);
  [size performClick:nil];
  primary = (NSTextField *)view_with_identifier(panel.contentView, @"livePrimary");
  assert(primary.font.pointSize == 18);
  assert(!panel.isKeyWindow && NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);
  /* Back to the medium size used by the remaining design screens. */
  [size performClick:nil];
  [size performClick:nil];
  primary = (NSTextField *)view_with_identifier(panel.contentView, @"livePrimary");
  assert(primary.font.pointSize == 16);

  /* Enough turns for the follow and missing-language previews. */
  for (int index = 3; index < 40; index++) append_live_turn(app, index);
  [live refresh];

  /* Scrolling back stops following and offers a way back to live. */
  NSScrollView *scroll = [live valueForKey:@"scroll"];
  NSButton *back = (NSButton *)view_with_identifier(content, @"liveBack");
  assert(scroll && back);
  assert(live_panel_at_bottom(scroll) && back.hidden);
  [scroll.contentView scrollToPoint:NSMakePoint(0, 0)];
  [scroll reflectScrolledClipView:scroll.contentView];
  assert(!back.hidden && view_has_text(content, @"Torna al live"));
  write_panel_preview(live, previews, @"scrolled-back.png");
  append_live_turn(app, 40);
  [live refresh];
  assert(!live_panel_at_bottom(scroll) && !back.hidden);
  [back performClick:nil];
  assert(back.hidden && live_panel_at_bottom(scroll));
  append_live_turn(app, 41);
  [live refresh];
  assert(live_panel_at_bottom(scroll) && back.hidden);

  /* Missing language: the original stays, the header offers Settings. */
  pthread_mutex_lock(&app->live_lock);
  app->live_language_missing = true;
  pthread_mutex_unlock(&app->live_lock);
  [live refresh];
  NSButton *language = (NSButton *)view_with_identifier(panel.contentView, @"liveLanguage");
  assert(language && !language.hidden && language.toolTip.length && language.accessibilityLabel.length);
  assert(view_has_text(panel.contentView, @"Solo originale"));
  assert(view_has_text(panel.contentView, @"English sentence 0 about the rollback."));
  /* Translations that succeeded before the pack went missing stay readable:
     the badge describes the pack, not what was already translated. */
  assert(view_has_text(panel.contentView, @"Frase italiana 0 sul rollback."));
  write_panel_preview(live, previews, @"missing-language.png");
  /* A turn without a translation is quieter than a translated one. */
  NSTextField *original = (NSTextField *)view_with_identifier(panel.contentView, @"livePrimary");
  assert(original.font.pointSize == 16);
  AscoltoSettingsWindow *settings = [controller valueForKey:@"settingsWindow"];
  [settings setValue:@YES forKey:@"busy"];
  [language performClick:nil];
  assert(settings.window.visible);
  assert([[settings valueForKey:@"category"] isEqual:@"Live translation"]);
  [settings.window close];
  assert(!panel.isKeyWindow && NSApp.keyWindow != panel);
  pthread_mutex_lock(&app->live_lock);
  app->live_language_missing = false;
  pthread_mutex_unlock(&app->live_lock);
  [live refresh];

  /* Pause and stop live in the footer; close stays in the header. */
  NSView *header = [live valueForKey:@"header"], *footer = [live valueForKey:@"footer"];
  NSButton *pause = (NSButton *)view_with_identifier(content, @"livePause");
  NSButton *stop = (NSButton *)view_with_identifier(content, @"liveStop");
  assert_round(pause);
  assert_round(stop);
  NSButton *close = (NSButton *)view_with_identifier(content, @"liveClose");
  assert(pause.superview == footer && stop.superview == footer && close.superview == header);
  assert(pause.toolTip.length && pause.accessibilityLabel.length);
  assert(close.toolTip.length && close.accessibilityLabel.length);

  NSTextField *footerText = (NSTextField *)view_with_identifier(content, @"liveFooter");
  assert(footerText && [footerText.stringValue isEqual:@"Escluso dalla condivisione quando possibile"]);

  /* Live application of hide on share to already created panel */
  [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"livePanelHideOnShare"];
  [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
  assert(panel.sharingType == NSWindowSharingReadOnly);
  assert([footerText.stringValue isEqual:@""]); /* Defect 2: footer note hidden when option is off */

  [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"livePanelHideOnShare"];
  [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
  assert(panel.sharingType == NSWindowSharingNone);
  assert([footerText.stringValue isEqual:@"Escluso dalla condivisione quando possibile"]);

  /* Live application of font size to already created panel */
  [NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"livePanelTextSize"];
  [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
  assert(live.textSize == 18);
  NSTextField *pri = (NSTextField *)view_with_identifier(content, @"livePrimary");
  assert(pri && pri.font.pointSize == 18);

  [NSUserDefaults.standardUserDefaults setInteger:0 forKey:@"livePanelTextSize"];
  [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
  assert(live.textSize == 14);
  pri = (NSTextField *)view_with_identifier(content, @"livePrimary");
  assert(pri && pri.font.pointSize == 14);

  [NSUserDefaults.standardUserDefaults setInteger:1 forKey:@"livePanelTextSize"];
  [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
  assert(live.textSize == 16);
  pri = (NSTextField *)view_with_identifier(content, @"livePrimary");
  assert(pri && pri.font.pointSize == 16);

  [stop performClick:nil];
  assert([stop.attributedTitle.string containsString:@"Termina?"]);
  assert(!panel.isKeyWindow && NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);
  assert(footerText && [footerText.stringValue isEqual:@"Clic per confermare"]);
  assert(app->state == ASCOLTO_STATE_RECORDING);
  write_panel_preview(live, previews, @"stop-confirmation.png");
  [close performClick:nil];
  assert(!panel.visible);
  /* Closing never ends the recording. */
  assert(app->state == ASCOLTO_STATE_RECORDING);

  /* Defect 3: Close / stay-open on stop */
  /* Case A: livePanelStayOpen is OFF (default): panel closes on stop, but not on pause or mere refresh */
  [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"livePanelStayOpen"];
  [live show];
  assert(panel.visible);
  app->state = ASCOLTO_STATE_RECORDING;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(panel.visible);
  /* Pausing does not close the panel */
  app->state = ASCOLTO_STATE_PAUSED;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(panel.visible);
  /* Resume */
  app->state = ASCOLTO_STATE_RECORDING;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(panel.visible);
  /* Stopping closes the panel */
  app->state = ASCOLTO_STATE_IDLE;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(!panel.visible);
  /* Mere refresh while idle does not close an opened panel */
  [live show];
  assert(panel.visible);
  [live refresh];
  assert(panel.visible);
  [live hide];

  /* Case B: livePanelStayOpen is ON: panel stays open after stop */
  [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"livePanelStayOpen"];
  [live show];
  assert(panel.visible);
  app->state = ASCOLTO_STATE_RECORDING;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(panel.visible);
  /* Stopping keeps panel open */
  app->state = ASCOLTO_STATE_IDLE;
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  assert(panel.visible);
  [live hide];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelStayOpen"];

  /* Restore user defaults */
  if (prevTextSize) [NSUserDefaults.standardUserDefaults setObject:prevTextSize forKey:@"livePanelTextSize"];
  else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelTextSize"];
  if (prevHideOnShare) [NSUserDefaults.standardUserDefaults setObject:prevHideOnShare forKey:@"livePanelHideOnShare"];
  else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelHideOnShare"];
  if (prevStayOpen) [NSUserDefaults.standardUserDefaults setObject:prevStayOpen forKey:@"livePanelStayOpen"];
  else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelStayOpen"];

  panel.appearance = nil;
  app->state = ASCOLTO_STATE_IDLE;
  ascolto_live_app_publish_snapshot(app);
  if (savedLanguage[0]) setenv("ASCOLTO_UI_LANGUAGE", savedLanguage, 1);
  else unsetenv("ASCOLTO_UI_LANGUAGE");
}

/* Search uses the same seam as the panel: the real field editor, the header
 * arrows and the close controls. Fixture copy follows the design screen. */
static void clear_live_turns(ascolto_live_app_t *app) {
  pthread_mutex_lock(&app->live_lock);
  ascolto_live_turns_reset(&app->live_turns);
  pthread_mutex_unlock(&app->live_lock);
}

static void append_search_turn(ascolto_live_app_t *app, const char *time,
                               const char *original, const char *translation) {
  /* The fixture names the minute; the store keeps the timeline start and the
   * panel derives the label again. */
  int minutes = 0, seconds = 0;
  sscanf(time, "%d:%d", &minutes, &seconds);
  pthread_mutex_lock(&app->live_lock);
  ascolto_live_turns_append(&app->live_turns, ASCOLTO_CHANNEL_SYS,
                            (double)(minutes * 60 + seconds),
                            (double)(minutes * 60 + seconds + 2), "en",
                            original, translation);
  pthread_mutex_unlock(&app->live_lock);
}

static void verify_live_panel_search(AscoltoMenuController *controller,
                                     ascolto_live_app_t *app,
                                     NSString *previews) {
  const char *previousLanguage = getenv("ASCOLTO_UI_LANGUAGE");
  char savedLanguage[16] = {0};
  if (previousLanguage)
    snprintf(savedLanguage, sizeof(savedLanguage), "%s", previousLanguage);
  setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
  ascolto_live_app_set_live_translation(app, true);
  [controller rebuildMenu];
  app->state = ASCOLTO_STATE_RECORDING;
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  app->session_start_epoch_s =
      (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 754.0;
  clear_live_turns(app);
  append_search_turn(app, "00:12", "We should ship the beta next week.",
                     "Dovremmo rilasciare la beta la prossima settimana.");
  append_search_turn(app, "00:41", "I need to test the rollback first.",
                     "Devo prima testare il rollback.");
  append_search_turn(app, "01:05", "Let’s make a decision by Friday.",
                     "Prendiamo una decisione entro venerdì.");
  ascolto_live_app_publish_snapshot(app);

  NSMenuItem *showPanel = find_action(controller.statusMenu, @selector(onShowLivePanel:));
  assert(showPanel && showPanel.enabled);
  assert([NSApp sendAction:showPanel.action to:showPanel.target from:showPanel]);
  AscoltoLivePanel *live = [controller valueForKey:@"livePanel"];
  NSPanel *panel = live.panel;
  assert(panel.visible);
  panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [live refresh];
  [panel.contentView layoutSubtreeIfNeeded];

  NSView *content = panel.contentView;
  NSButton *search = (NSButton *)view_with_identifier(content, @"liveSearch");
  assert(search && search.toolTip.length && search.accessibilityLabel.length);
  /* The panel is still passive until the magnifier is clicked. */
  assert(!panel.isKeyWindow && NSApp.keyWindow != panel);
  [search performClick:nil];
  /* Search takes the keyboard; every other panel control refuses it. */
  assert(panel.canBecomeKeyWindow);
  assert(NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);
  NSView *searchBar = [live valueForKey:@"searchBar"];
  assert(searchBar && !searchBar.hidden && NSHeight(searchBar.frame) > 40);
  NSTextField *field = (NSTextField *)[live valueForKey:@"searchField"];
  NSTextView *editor = (NSTextView *)field.currentEditor;
  assert(editor && panel.firstResponder == editor);
  for (NSString *identifier in @[@"liveSearch", @"liveSize", @"liveClose",
                                 @"livePause", @"liveStop", @"liveLanguage",
                                 @"liveSearchPrev", @"liveSearchNext",
                                 @"liveSearchClose", @"liveBack"]) {
    NSButton *button = (NSButton *)view_with_identifier(content, identifier);
    if (button) assert(button.refusesFirstResponder);
  }

  /* Search covers the translation and the original, current match first. */
  [editor selectAll:nil];
  [[editor textStorage] replaceCharactersInRange:NSMakeRange(0, editor.string.length)
                                      withString:@"rollback"];
  [editor didChangeText];
  [panel.contentView layoutSubtreeIfNeeded];
  NSTextField *count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert(count && [count.stringValue isEqual:@"1 di 2"]);
  NSMutableArray<NSView *> *primaries = [NSMutableArray array];
  NSMutableArray<NSView *> *secondaries = [NSMutableArray array];
  collect_views_with_identifier(content, @"livePrimary", primaries);
  collect_views_with_identifier(content, @"liveSecondary", secondaries);
  assert(primaries.count == 3 && secondaries.count == 3);
  NSTextField *primary = (NSTextField *)primaries[1];
  NSTextField *secondary = (NSTextField *)secondaries[1];
  assert([primary.stringValue isEqual:@"Devo prima testare il rollback."]);
  assert([secondary.stringValue isEqual:@"I need to test the rollback first."]);
  NSColor *currentHighlight = search_highlight_at(primary, @"rollback");
  NSColor *otherHighlight = search_highlight_at(secondary, @"rollback");
  assert(currentHighlight && otherHighlight &&
         ![currentHighlight isEqual:otherHighlight]);
  assert(!search_highlight_at(primaries[0], @"Dovremmo"));
  [panel.appearance performAsCurrentDrawingAppearance:^{
    NSColor *current = [currentHighlight colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *other = [otherHighlight colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    assert(fabs(current.redComponent - 246.0 / 255.0) < 0.02 &&
           fabs(current.greenComponent - 198.0 / 255.0) < 0.02 &&
           fabs(current.blueComponent - 91.0 / 255.0) < 0.02);
    assert(fabs(other.redComponent - 255.0 / 255.0) < 0.02 &&
           fabs(other.greenComponent - 241.0 / 255.0) < 0.02 &&
           fabs(other.blueComponent - 214.0 / 255.0) < 0.02);
  }];
  /* The latest-turn box steps aside while matches are highlighted. */
  for (NSView *view in [[live valueForKey:@"turns"] arrangedSubviews])
    assert(![[view valueForKey:@"highlighted"] boolValue]);
  write_panel_preview(live, previews, @"search.png");
  panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  [panel.appearance performAsCurrentDrawingAppearance:^{
    write_panel_preview(live, previews, @"search-dark.png");
  }];
  panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

  /* The row follows the panel down to its design minimum and back. */
  [panel setContentSize:NSMakeSize(360, 420)];
  [panel.contentView layoutSubtreeIfNeeded];
  NSView *pill = view_with_identifier(content, @"liveSearchBar");
  NSView *closeSearch = view_with_identifier(content, @"liveSearchClose");
  assert(NSWidth(pill.frame) == 326);
  assert(NSMaxX([closeSearch convertRect:closeSearch.bounds toView:content]) < 360);
  [panel setContentSize:NSMakeSize(420, 560)];
  [panel.contentView layoutSubtreeIfNeeded];
  assert(NSWidth(pill.frame) == 386);

  /* Arrows walk the occurrences and wrap. */
  NSButton *previous = (NSButton *)view_with_identifier(content, @"liveSearchPrev");
  NSButton *next = (NSButton *)view_with_identifier(content, @"liveSearchNext");
  assert(previous && next && previous.toolTip.length && previous.accessibilityLabel.length);
  assert(next.toolTip.length && next.accessibilityLabel.length);
  [next performClick:nil];
  count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert([count.stringValue isEqual:@"2 di 2"]);
  [next performClick:nil];
  count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert([count.stringValue isEqual:@"1 di 2"]);
  [previous performClick:nil];
  count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert([count.stringValue isEqual:@"2 di 2"]);

  /* A query with no occurrence says so and disables the arrows. */
  [editor selectAll:nil];
  [[editor textStorage] replaceCharactersInRange:NSMakeRange(0, editor.string.length)
                                      withString:@"assente"];
  [editor didChangeText];
  count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert([count.stringValue isEqual:@"Nessun risultato"]);
  assert(!next.enabled && !previous.enabled);

  /* Auto-follow stops while searching; new turns still arrive. */
  [editor selectAll:nil];
  [[editor textStorage] replaceCharactersInRange:NSMakeRange(0, editor.string.length)
                                      withString:@""];
  [editor didChangeText];
  count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert([count.stringValue isEqual:@""]);
  NSScrollView *scroll = [live valueForKey:@"scroll"];
  NSButton *back = (NSButton *)view_with_identifier(content, @"liveBack");
  assert(scroll && back && live_panel_at_bottom(scroll) && back.hidden);
  for (int index = 4; index < 34; index++) {
    char time[8], original[96], translation[96];
    snprintf(time, sizeof(time), "%02d:%02d", index / 60, index % 60);
    snprintf(original, sizeof(original), "Sentence %d about the plan.", index);
    snprintf(translation, sizeof(translation), "Frase %d sul piano.", index);
    append_search_turn(app, time, original, translation);
  }
  ascolto_live_app_publish_snapshot(app);
  [live refresh];
  [panel.contentView layoutSubtreeIfNeeded];
  assert(!live_panel_at_bottom(scroll) && back.hidden);
  /* Capture and translation are untouched by the search surface. */
  assert(app->state == ASCOLTO_STATE_RECORDING);
  ascolto_live_turns_t liveTurns = {0};
  ascolto_live_app_copy_live_state(app, &liveTurns, NULL, 0, NULL, NULL);
  assert(liveTurns.count > 0);
  const ascolto_live_turn_t *newest = &liveTurns.turns[liveTurns.count - 1];
  assert(!strcmp(newest->text, "Sentence 33 about the plan."));
  assert(!strcmp(newest->translation, "Frase 33 sul piano."));
  ascolto_live_snapshot_t snapshot;
  ascolto_live_app_read_snapshot(app, &snapshot);
  assert(snapshot.config.live_translation && snapshot.state == ASCOLTO_STATE_RECORDING);

  /* Escape closes search and returns focus to the call app. */
  [editor doCommandBySelector:@selector(cancelOperation:)];
  assert(searchBar.hidden);
  assert(panel.visible && !panel.isKeyWindow && NSApp.keyWindow != panel);
  assert(!field.currentEditor && panel.firstResponder == (NSResponder *)panel);
  assert(NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);
  /* Auto-follow resumes after search and the latest turn is highlighted again. */
  assert(live_panel_at_bottom(scroll) && back.hidden);
  assert([[[[live valueForKey:@"turns"] arrangedSubviews].lastObject valueForKey:@"highlighted"] boolValue]);
  count = (NSTextField *)view_with_identifier(content, @"liveSearchCount");
  assert([count.stringValue isEqual:@""]);

  /* The search close button returns the keyboard too. */
  [search performClick:nil];
  assert(!searchBar.hidden && field.currentEditor);
  NSButton *searchClose = (NSButton *)view_with_identifier(content, @"liveSearchClose");
  assert(searchClose && searchClose.toolTip.length && searchClose.accessibilityLabel.length);
  [searchClose performClick:nil];
  assert(searchBar.hidden && !field.currentEditor && panel.visible);

  /* Closing the panel while searching also gives the keyboard back. */
  [search performClick:nil];
  assert(!searchBar.hidden && field.currentEditor);
  assert(panel.firstResponder == (NSResponder *)field.currentEditor);
  NSButton *close = (NSButton *)view_with_identifier(content, @"liveClose");
  assert(close && close.toolTip.length && close.accessibilityLabel.length);
  [close performClick:nil];
  assert(!panel.visible && !panel.isKeyWindow && !field.currentEditor);
  assert(app->state == ASCOLTO_STATE_RECORDING);
  [NSApp sendAction:showPanel.action to:showPanel.target from:showPanel];
  assert(panel.visible && !panel.isKeyWindow);
  searchBar = [live valueForKey:@"searchBar"];
  assert(searchBar.hidden);

  clear_live_turns(app);
  for (int i = 0; i < ASCOLTO_LIVE_TURNS_MAX; ++i)
    append_search_turn(app, "01:00", "Recent sentence", NULL);
  [live refresh];
  append_search_turn(app, "02:00", "Replacement at capacity", NULL);
  [live refresh];
  assert(view_has_text(content, @"Replacement at capacity"));
  pthread_mutex_lock(&app->live_lock);
  uint32_t ordinal = app->live_turns.turns[app->live_turns.count - 1].ordinal;
  assert(ascolto_live_turns_replace(&app->live_turns, ASCOLTO_CHANNEL_SYS, ordinal, "Corrected at capacity"));
  assert(ascolto_live_turns_set_translation(&app->live_turns, ASCOLTO_CHANNEL_SYS, ordinal, "Corrected at capacity", "Italian at capacity", true));
  pthread_mutex_unlock(&app->live_lock);
  [live refresh];
  assert(view_has_text(content, @"Corrected at capacity") && view_has_text(content, @"Italian at capacity"));

  NSString *archived = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
  NSString *records = @"{\"event\":\"live_translation_start\",\"start_offset_s\":15}\n"
      "{\"event\":\"live_translation\",\"channel\":\"MIC\",\"turn\":1,\"start_s\":1,\"end_s\":2,\"text\":\"Old draft\"}\n"
      "{\"event\":\"refined\",\"channel\":\"MIC\",\"turns\":[{\"turn\":1,\"text\":\"Corrected phrase\"}]}\n"
      "{\"event\":\"translated\",\"channel\":\"MIC\",\"turn\":1,\"translation\":{\"text\":\"Archived-only translation\",\"status\":\"ok\"}}\n";
  assert([records writeToFile:archived atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
  pthread_mutex_lock(&app->live_lock);
  snprintf(app->live_turns.archive_path, sizeof(app->live_turns.archive_path), "%s", archived.fileSystemRepresentation);
  app->live_turns.archive_revision++;
  pthread_mutex_unlock(&app->live_lock);
  [search performClick:nil];
  editor = (NSTextView *)field.currentEditor;
  [[editor textStorage] replaceCharactersInRange:NSMakeRange(0, editor.string.length) withString:@"archived-only"];
  [editor didChangeText];
  for (int i = 0; i < 80 && ![count.stringValue isEqual:@"1 di 1"]; i++) pump_run_loop(0.05);
  assert([count.stringValue isEqual:@"1 di 1"]);
  assert(view_has_text(content, @"Archived-only translation") && view_has_text(content, @"Corrected phrase"));
  assert(view_has_text(content, @"00:16"));
  [[editor textStorage] replaceCharactersInRange:NSMakeRange(0, editor.string.length) withString:@"Corrected"];
  [editor didChangeText];
  for (int i = 0; i < 80 && ![count.stringValue isEqual:@"1 di 2"]; i++) pump_run_loop(0.05);
  assert([count.stringValue isEqual:@"1 di 2"] && view_has_text(content, @"Corrected phrase"));
  [next performClick:nil];
  assert([count.stringValue isEqual:@"2 di 2"] && view_has_text(content, @"Corrected at capacity"));
  [previous performClick:nil];
  assert(view_has_text(content, @"Corrected phrase"));
  pthread_mutex_lock(&app->live_lock);
  app->live_turns.archive_path[0] = 0;
  app->live_turns.write_failed = true;
  pthread_mutex_unlock(&app->live_lock);
  [live refresh];
  assert(!view_has_text(content, @"Archived-only translation"));
  assert(view_has_text(content, ASTR(@"Live captions could not be saved.")));
  clear_live_turns(app);
  assert([NSFileManager.defaultManager removeItemAtPath:archived error:NULL]);
  [searchClose performClick:nil];

  [close performClick:nil];
  panel.appearance = nil;
  app->state = ASCOLTO_STATE_IDLE;
  ascolto_live_app_publish_snapshot(app);
  if (savedLanguage[0]) setenv("ASCOLTO_UI_LANGUAGE", savedLanguage, 1);
  else unsetenv("ASCOLTO_UI_LANGUAGE");
}

static NSButton *find_button_with_action(NSView *view, SEL action) {
  if ([view isKindOfClass:NSButton.class] && [(NSButton *)view action] == action)
    return (NSButton *)view;
  for (NSView *child in view.subviews) {
    NSButton *found = find_button_with_action(child, action);
    if (found) return found;
  }
  return nil;
}

static NSButton *find_button_with_title(NSView *view, NSString *title) {
  if ([view isKindOfClass:NSButton.class]) {
    NSButton *b = (NSButton *)view;
    if ([b.title containsString:title] || [b.attributedTitle.string containsString:title])
      return b;
  }
  for (NSView *child in view.subviews) {
    NSButton *found = find_button_with_title(child, title);
    if (found) return found;
  }
  return nil;
}

static void write_onboarding_preview(NSView *canvas, NSString *directory, NSString *name) {
  [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
  [canvas layoutSubtreeIfNeeded];
  [canvas displayIfNeeded];
  assert(NSWidth(canvas.bounds) == 1080 && NSHeight(canvas.bounds) == 720);
  NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:NULL
                    pixelsWide:1080
                    pixelsHigh:720
                 bitsPerSample:8
               samplesPerPixel:4
                      hasAlpha:YES
                      isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace
                   bytesPerRow:0
                  bitsPerPixel:0];
  [canvas cacheDisplayInRect:canvas.bounds toBitmapImageRep:bitmap];
  NSString *path = [directory stringByAppendingPathComponent:name];
  assert([[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES]);
}

static void verify_onboarding(AscoltoMenuController *controller,
                              AscoltoSettingsWindow *mainWindow,
                              ascolto_live_app_t *app,
                              NSString *previewsDirectory) {
  const char *previousLanguage = getenv("ASCOLTO_UI_LANGUAGE");
  char savedLanguage[16] = {0};
  if (previousLanguage)
    snprintf(savedLanguage, sizeof(savedLanguage), "%s", previousLanguage);
  setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
  AscoltoSetUILanguagePreference(@"it");

  /* Acceptance criterion 2: AI and ready steps gone (max 3 steps: 0, 1, 2) */
  [controller showOnboarding];
  assert(controller.onboarding != nil);
  NSWindow *window = controller.onboarding.window;
  assert(window != nil);
  window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  NSView *canvas = window.contentView;
  pump_run_loop(0.2);

  /* Step 0: Welcome and privacy */
  assert([[controller.onboarding valueForKey:@"step"] integerValue] == 0);
  assert(view_contains_text(canvas, @"Ascolto trascrive le tue call, sul tuo Mac"));
  assert(view_contains_text(canvas, @"Registra quando parte una call e ti dà testo e riassunto."));
  assert(view_contains_text(canvas, @"L’audio resta sul Mac"));
  assert(view_contains_text(canvas, @"La trascrizione non usa il cloud."));
  assert(view_contains_text(canvas, @"Il cloud è una tua scelta"));
  assert(view_contains_text(canvas, @"Riassunti e trascrizione online sono spenti."));
  assert(view_contains_text(canvas, @"Avvisa chi partecipa"));
  assert(view_contains_text(canvas, @"Registrare richiede il consenso degli altri."));
  write_onboarding_preview(canvas, previewsDirectory, @"onboarding-1-benvenuto.png");

  /* Click Continua to go to step 1 (Permissions) */
  NSButton *continueBtn = find_button_with_title(canvas, @"Continua");
  assert(continueBtn != nil && continueBtn.enabled);
  [NSApp sendAction:continueBtn.action to:continueBtn.target from:continueBtn];
  pump_run_loop(0.2);
  assert([[controller.onboarding valueForKey:@"step"] integerValue] == 1);

  /* Step 1: Permissions
   * Acceptance criterion 1: Can continue without system audio, stating the consequence */
  pthread_mutex_lock(&app->snapshot_lock);
  app->snapshot.microphone_permission = ASCOLTO_PERMISSION_GRANTED;
  app->snapshot.audio_capture_permission = ASCOLTO_PERMISSION_DENIED;
  app->snapshot.accessibility_permission = ASCOLTO_PERMISSION_NOT_DETERMINED;
  app->snapshot.calendar_permission = ASCOLTO_PERMISSION_NOT_DETERMINED;
  pthread_mutex_unlock(&app->snapshot_lock);
  [controller.onboarding performSelector:@selector(render)];
  pump_run_loop(0.2);

  assert(view_contains_text(canvas, @"Servono due permessi"));
  assert(view_contains_text(canvas, @"Gli altri due sono facoltativi: puoi concederli più tardi."));
  assert(view_contains_text(canvas, @"Microfono"));
  assert(view_contains_text(canvas, @"Serve per trascrivere la tua voce."));
  assert(view_contains_text(canvas, @"Concesso"));
  assert(view_contains_text(canvas, @"Audio di sistema"));
  assert(view_contains_text(canvas, @"Serve per sentire gli altri partecipanti."));
  assert(view_contains_text(canvas, @"Manca"));
  assert(view_contains_text(canvas, @"Accessibilità"));
  assert(view_contains_text(canvas, @"Legge il titolo della finestra della call."));
  assert(view_contains_text(canvas, @"Non attivo"));
  assert(view_contains_text(canvas, @"Calendario"));
  assert(view_contains_text(canvas, @"Aggiunge titolo e partecipanti."));

  /* Stating the consequence of missing system audio */
  assert(view_contains_text(canvas, @"Senza audio di sistema registri solo il tuo microfono."));

  /* Can continue without system audio: button is present and enabled */
  continueBtn = find_button_with_title(canvas, @"Continua");
  assert(continueBtn != nil && continueBtn.enabled);
  write_onboarding_preview(canvas, previewsDirectory, @"onboarding-2-permessi.png");

  /* Click Continua to go to step 2 (Live translation) */
  [NSApp sendAction:continueBtn.action to:continueBtn.target from:continueBtn];
  pump_run_loop(0.2);
  assert([[controller.onboarding valueForKey:@"step"] integerValue] == 2);

  /* Step 2: Live translation */
  assert(view_contains_text(canvas, @"Vuoi la traduzione durante la call?"));
  assert(view_contains_text(canvas, @"Se le tue call sono in inglese, vedi l’italiano frase per frase."));
  assert(view_contains_text(canvas, @"Traduzione live"));
  assert(view_contains_text(canvas, @"Sul Mac: nessun testo va al cloud"));
  assert(view_contains_text(canvas, @"Puoi cambiarla quando vuoi dalle Impostazioni o dalla menu bar."));

  /* Toggle live translation */
  NSSwitch *toggle = [controller.onboarding valueForKey:@"liveToggle"];
  assert(toggle != nil);
  toggle.state = NSControlStateValueOn;
  [NSApp sendAction:toggle.action to:toggle.target from:toggle];
  pump_run_loop(0.2);
  assert(app->config.live_translation == true);

  write_onboarding_preview(canvas, previewsDirectory, @"onboarding-3-traduzione-live.png");

  /* Acceptance criterion 2: AI and ready steps are gone.
   * Clicking "Inizia" completes onboarding directly without any AI/ready steps. */
  NSButton *startBtn = find_button_with_title(canvas, @"Inizia");
  assert(startBtn != nil && startBtn.enabled);
  [NSApp sendAction:startBtn.action to:startBtn.target from:startBtn];
  pump_run_loop(0.2);
  assert([[NSUserDefaults standardUserDefaults] boolForKey:@"onboardingComplete"] == YES);
  assert(!window.isVisible);
  assert([[controller.onboarding valueForKey:@"step"] integerValue] <= 2);

  /* Acceptance criterion 3: Can be reopened from General */
  [controller prepareSettings];
  [controller.settingsWindow showSection:@"General"];
  pump_run_loop(0.2);
  NSButton *showIntro = find_button_with_action(mainWindow.window.contentView, @selector(onShowOnboarding:));
  assert(showIntro != nil);
  [NSApp sendAction:showIntro.action to:showIntro.target from:showIntro];
  pump_run_loop(0.2);
  assert(controller.onboarding.window.isVisible);
  assert([[controller.onboarding valueForKey:@"step"] integerValue] == 0);
  assert(view_contains_text(controller.onboarding.window.contentView, @"Ascolto trascrive le tue call, sul tuo Mac"));
  [controller.onboarding close];
  [mainWindow.window close];
  pump_run_loop(0.1);

  if (savedLanguage[0]) setenv("ASCOLTO_UI_LANGUAGE", savedLanguage, 1);
  else unsetenv("ASCOLTO_UI_LANGUAGE");
}

static void render_menu_to_png(NSMenu *menu, NSString *directory, NSString *name) {
  CGFloat width = 280;
  CGFloat totalHeight = 12;
  for (NSMenuItem *item in menu.itemArray) {
    if (item.view) totalHeight += item.view.frame.size.height;
    else if (item.isSeparatorItem) totalHeight += 9;
    else totalHeight += 28;
  }

  NSWindow *host = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, totalHeight)
                                               styleMask:NSWindowStyleMaskBorderless
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
  host.releasedWhenClosed = NO;
  host.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

  AscoltoFillView *card = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, width, totalHeight)];
  card.wantsLayer = YES;
  card.fillColor = AscoltoTheme.card;
  card.borderColor = AscoltoTheme.rule;
  card.borderWidth = 1.0;
  card.cornerRadius = 14.0;
  card.topLeftOrigin = YES;
  host.contentView = card;

  [host layoutIfNeeded];

  CGFloat curY = 6;
  for (NSMenuItem *item in menu.itemArray) {
    if (item.view) {
      NSView *view = item.view;
      item.view = nil;
      [view removeFromSuperview];
      [view removeConstraints:view.constraints];
      view.translatesAutoresizingMaskIntoConstraints = YES;
      view.autoresizingMask = 0;
      [card addSubview:view];
      [view setFrame:NSMakeRect(0, curY, width, view.frame.size.height)];
      curY += view.frame.size.height;
    } else if (item.isSeparatorItem) {
      NSView *rule = [AscoltoTheme ruleView];
      [card addSubview:rule];
      rule.frame = NSMakeRect(14, curY + 4, width - 28, 1);
      curY += 9;
    } else {
      BOOL hasCheck = (item.state == NSControlStateValueOn);
      if (hasCheck) {
        NSTextField *check = [NSTextField labelWithString:@"✓"];
        check.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        check.textColor = AscoltoTheme.ink;
        [card addSubview:check];
        check.frame = NSMakeRect(14, curY + 5, 16, 18);
      }
      CGFloat textX = 34;
      NSTextField *title = [NSTextField labelWithString:item.title ?: @""];
      title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
      title.textColor = AscoltoTheme.ink;
      [card addSubview:title];
      title.frame = NSMakeRect(textX, curY + 5, 170, 18);

      if (item.keyEquivalent.length) {
        NSMutableString *keyStr = [NSMutableString string];
        if (item.keyEquivalentModifierMask & NSEventModifierFlagControl) [keyStr appendString:@"⌃"];
        if (item.keyEquivalentModifierMask & NSEventModifierFlagOption) [keyStr appendString:@"⌥"];
        if (item.keyEquivalentModifierMask & NSEventModifierFlagShift) [keyStr appendString:@"⇧"];
        if (item.keyEquivalentModifierMask & NSEventModifierFlagCommand || item.keyEquivalentModifierMask == 0) [keyStr appendString:@"⌘"];
        [keyStr appendString:item.keyEquivalent.uppercaseString];

        NSTextField *key = [NSTextField labelWithString:keyStr];
        key.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
        key.textColor = AscoltoTheme.muted;
        key.alignment = NSTextAlignmentRight;
        [card addSubview:key];
        key.frame = NSMakeRect(width - 70, curY + 5, 56, 18);
      }
      curY += 28;
    }
  }

  [card displayIfNeeded];

  NSBitmapImageRep *rep = [card bitmapImageRepForCachingDisplayInRect:card.bounds];
  [card cacheDisplayInRect:card.bounds toBitmapImageRep:rep];
  NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  assert(png && [png writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES]);
  [host close];
}

/* Ticket 23: pause is a state of the open session. Synthetic PCM goes through
 * the real feed seam; paused samples become equal-duration silence before the
 * pending buffer, the transcript chunker, the live runtime and the raw files
 * that the post-call worker transcribes. No microphone or model is used. */
static float *read_f32_file(const char *path, size_t *count) {
  FILE *file = fopen(path, "rb");
  assert(file);
  assert(!fseek(file, 0, SEEK_END));
  long bytes = ftell(file);
  assert(bytes >= 0 && bytes % (long)sizeof(float) == 0);
  rewind(file);
  size_t samples = (size_t)bytes / sizeof(float);
  float *pcm = calloc(samples + 1, sizeof(float));
  assert(pcm);
  assert(fread(pcm, sizeof(float), samples, file) == samples);
  fclose(file);
  *count = samples;
  return pcm;
}

static BOOL pcm_region_is_zero(const float *pcm, size_t count, size_t from, size_t to) {
  assert(to <= count && from <= to);
  for (size_t index = from; index < to; index++)
    if (pcm[index] != 0.0f) return NO;
  return YES;
}

static BOOL pcm_region_has_signal(const float *pcm, size_t count, size_t from, size_t to) {
  assert(to <= count && from <= to);
  for (size_t index = from; index < to; index++)
    if (fabsf(pcm[index]) > 0.1f) return YES;
  return NO;
}

static void feed_pause_tone(ascolto_live_app_t *app, double hz, int samples) {
  float frame[ASCOLTO_FRAME_SAMPLES];
  for (int position = 0; position < samples; position += ASCOLTO_FRAME_SAMPLES) {
    int count = MIN(ASCOLTO_FRAME_SAMPLES, samples - position);
    for (int index = 0; index < count; index++)
      frame[index] = 0.5f * sinf(2.0f * (float)M_PI * (float)hz *
                                 (float)(position + index) / ASCOLTO_SAMPLE_RATE);
    ascolto_live_app_feed_audio(app, ASCOLTO_CHANNEL_SYS, frame, count);
    ascolto_live_app_feed_audio(app, ASCOLTO_CHANNEL_MIC, frame, count);
  }
}

static void attach_pause_capture(ascolto_live_app_t *app, const char *directory,
                                 const char *tag, char *mic_path, size_t mic_cap,
                                 char *sys_path, size_t sys_cap) {
  snprintf(mic_path, mic_cap, "%s/%s-mic.f32", directory, tag);
  snprintf(sys_path, sys_cap, "%s/%s-sys.f32", directory, tag);
  pthread_mutex_lock(&app->lock);
  app->files.mic_raw = fopen(mic_path, "wb");
  app->files.sys_raw = fopen(sys_path, "wb");
  pthread_mutex_unlock(&app->lock);
  assert(app->files.mic_raw && app->files.sys_raw);
}

static int64_t pause_session_duration_ms(const char *directory, int64_t session, char *state,
                                        size_t state_cap) {
  sqlite3 *db = open_database(directory);
  sqlite3_stmt *statement = NULL;
  assert(sqlite3_prepare_v2(db,
      "SELECT state,json_extract(metadata_json,'$.duration_s') FROM sessions WHERE id=?1",
      -1, &statement, NULL) == SQLITE_OK);
  sqlite3_bind_int64(statement, 1, session);
  assert(sqlite3_step(statement) == SQLITE_ROW);
  snprintf(state, state_cap, "%s", (const char *)sqlite3_column_text(statement, 0));
  int64_t duration = (int64_t)llround(sqlite3_column_double(statement, 1) * 1000.0);
  sqlite3_finalize(statement);
  sqlite3_close(db);
  return duration;
}

static void verify_recording_pause(NSString *panelPreviews, NSString *menuPreviews) {
  char directory[] = "/tmp/ascolto-pause-macos-XXXXXX";
  assert(mkdtemp(directory));
  char config[600];
  snprintf(config, sizeof(config), "%s/config.json", directory);
  FILE *file = fopen(config, "w");
  assert(file);
  fprintf(file, "{\"auto_trigger_mic\":false,\"save_audio\":false,\"language\":\"it\",\"output_dir\":");
  ascolto_write_json_string(file, directory);
  fprintf(file, "}");
  fclose(file);

  ascolto_live_app_t app;
  assert(!ascolto_live_app_init(&app, NULL, config));
  ascolto_live_snapshot_t snapshot;
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_IDLE && !snapshot.session_paused);

  AscoltoMenuController *menu = [[AscoltoMenuController alloc] init];
  menu.app = &app;
  menu.statusMenu = [[NSMenu alloc] initWithTitle:@"Pause regression"];
  menu.statusMenu.autoenablesItems = NO;
  char mic_path[700], sys_path[700];

  /* Manual call: pause through the menu action, resume the same call, then
   * stop while paused. The whole pause must stay on the timeline as silence. */
  app.config.live_translation = true;
  assert(!ascolto_live_app_start_session(&app, true));
  int64_t session = app.files.database_session;
  assert(session > 0);
  attach_pause_capture(&app, directory, "manual", mic_path, sizeof(mic_path),
                       sys_path, sizeof(sys_path));
  feed_pause_tone(&app, 440.0, 16000);

  /* The live panel's pause button uses the same session action as the menu. */
  [menu performSelector:@selector(onShowLivePanel:) withObject:nil];
  AscoltoLivePanel *live = [menu valueForKey:@"livePanel"];
  assert(live && live.panel.visible);
  [live refresh];
  NSButton *livePause = (NSButton *)view_with_identifier(live.panel.contentView, @"livePause");
  assert(livePause);
  [livePause performClick:nil];
  pump_run_loop(1.0);
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(app.state == ASCOLTO_STATE_RECORDING && snapshot.state == ASCOLTO_STATE_RECORDING);
  assert(snapshot.session_paused && app.session_paused);
  /* Pausing never ends the recording or starts another call. */
  assert(app.files.database_session == session);
  assert(snapshot.mic_samples == 16000 && snapshot.sys_samples == 16000);
  [live refresh];

  /* Menu, card source and panel read the same paused session. */
  snprintf(app.call_meta.calendar_title, sizeof(app.call_meta.calendar_title), "Design review");
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  app.session_start_epoch_s = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 754.0;
  ascolto_live_app_publish_snapshot(&app);
  [menu rebuildMenu];
  NSView *header = menu.statusMenu.itemArray.firstObject.view;
  assert(header && view_contains_text(header, @"In pausa · 12:34"));
  assert(view_contains_text(header, @"Design review"));
  NSMenuItem *pauseItem = find_action(menu.statusMenu, @selector(onTogglePause:));
  assert(pauseItem && [pauseItem.title isEqual:@"Continua"]);
  assert(find_action(menu.statusMenu, @selector(onStopRecording:)) != nil);
  render_menu_to_png(menu.statusMenu, menuPreviews, @"10_Menu_bar_-_in_pausa.png");
  app.call_meta.calendar_title[0] = '\0';
  [menu rebuildMenu];

  id previousHideOnShare = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelHideOnShare"];
  [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"livePanelHideOnShare"];
  [live applySettings];
  live.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  [live refresh];
  NSTextField *stateText = (NSTextField *)view_with_identifier(live.panel.contentView, @"liveState");
  assert(stateText && [stateText.stringValue isEqual:@"In pausa · 12:34"]);
  livePause = (NSButton *)view_with_identifier(live.panel.contentView, @"livePause");
  assert(livePause && [livePause.accessibilityLabel isEqual:@"Continua"] &&
         [livePause.toolTip isEqual:@"Continua"]);
  NSTextField *liveFooter = (NSTextField *)view_with_identifier(live.panel.contentView, @"liveFooter");
  assert(liveFooter && [liveFooter.stringValue isEqual:@"Escluso dalla condivisione quando possibile"]);
  write_panel_preview(live, panelPreviews, @"paused.png");

  /* A loud tone during the pause must not reach the consumer at all. */
  feed_pause_tone(&app, 880.0, 32000);
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_RECORDING && snapshot.session_paused);
  assert(app.mic_chunks.total_samples_processed == 48000);
  assert(app.sys_chunks.total_samples_processed == 48000);
  assert(app.pending_audio_count[ASCOLTO_CHANNEL_MIC] == 0 &&
         app.pending_audio_count[ASCOLTO_CHANNEL_SYS] == 0);
  for (int channel = 0; channel < 2; channel++) {
    ascolto_audio_chunker_t *chunker = channel == ASCOLTO_CHANNEL_MIC ? &app.mic_chunks : &app.sys_chunks;
    assert(pcm_region_has_signal(chunker->buffer, 48000, 0, 16000));
    assert(pcm_region_is_zero(chunker->buffer, 48000, 16000, 48000));
  }

  /* Resume from the panel continues the same call; the post-pause tone is
   * audible again. */
  [livePause performClick:nil];
  pump_run_loop(1.0);
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.session_paused == false && snapshot.state == ASCOLTO_STATE_RECORDING);
  assert(app.files.database_session == session);
  [live refresh];
  stateText = (NSTextField *)view_with_identifier(live.panel.contentView, @"liveState");
  assert(stateText && [stateText.stringValue containsString:@"In ascolto ·"]);
  feed_pause_tone(&app, 660.0, 16000);
  [menu rebuildMenu];

  /* Stop is available while paused and must keep the last silence. */
  pauseItem = find_action(menu.statusMenu, @selector(onTogglePause:));
  assert(pauseItem && [pauseItem.title isEqual:@"Pausa"]);
  assert([NSApp sendAction:pauseItem.action to:pauseItem.target from:pauseItem]);
  pump_run_loop(1.0);
  feed_pause_tone(&app, 990.0, 16000);
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.session_paused && app.mic_chunks.total_samples_processed == 80000);
  NSMenuItem *stopItem = find_action(menu.statusMenu, @selector(onStopRecording:));
  assert(stopItem != nil);
  assert([NSApp sendAction:stopItem.action to:stopItem.target from:stopItem]);
  pump_run_loop(2.0);
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_IDLE && snapshot.session_paused == false &&
         app.state == ASCOLTO_STATE_IDLE);

  size_t mic_count = 0, sys_count = 0;
  float *mic_pcm = read_f32_file(mic_path, &mic_count);
  float *sys_pcm = read_f32_file(sys_path, &sys_count);
  assert(mic_count == 80000 && sys_count == 80000);
  for (int channel = 0; channel < 2; channel++) {
    const float *pcm = channel == ASCOLTO_CHANNEL_MIC ? mic_pcm : sys_pcm;
    assert(pcm_region_has_signal(pcm, 80000, 0, 16000));
    assert(pcm_region_is_zero(pcm, 80000, 16000, 48000));
    assert(pcm_region_has_signal(pcm, 80000, 48000, 64000));
    assert(pcm_region_is_zero(pcm, 80000, 64000, 80000));
  }
  free(mic_pcm);
  free(sys_pcm);
  char state[32];
  assert(pause_session_duration_ms(directory, session, state, sizeof(state)) == 5000);
  assert(!strcmp(state, "completed"));
  app.config.live_translation = false;

  /* A pause that starts inside a pending frame still clears every paused
   * sample; the 100 pre-pause samples stay part of the timeline. */
  assert(!ascolto_live_app_start_session(&app, true));
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(!snapshot.session_paused);
  int64_t boundary_session = app.files.database_session;
  attach_pause_capture(&app, directory, "boundary", mic_path, sizeof(mic_path),
                       sys_path, sizeof(sys_path));
  feed_pause_tone(&app, 440.0, 100);
  ascolto_live_app_set_paused(&app, true);
  feed_pause_tone(&app, 880.0, 2100);
  assert(app.mic_chunks.total_samples_processed == 6 * ASCOLTO_FRAME_SAMPLES);
  assert(app.pending_audio_count[ASCOLTO_CHANNEL_MIC] == 280);
  assert(app.pending_audio_count[ASCOLTO_CHANNEL_SYS] == 280);
  assert(pcm_region_has_signal(app.mic_chunks.buffer, 1920, 0, 100));
  assert(pcm_region_is_zero(app.mic_chunks.buffer, 1920, 100, 1920));
  assert(pcm_region_is_zero(app.sys_chunks.buffer, 1920, 100, 1920));
  assert(pcm_region_is_zero(app.pending_audio[ASCOLTO_CHANNEL_MIC], 280, 0, 280));
  assert(pcm_region_is_zero(app.pending_audio[ASCOLTO_CHANNEL_SYS], 280, 0, 280));
  ascolto_live_app_set_paused(&app, false);
  feed_pause_tone(&app, 660.0, 10);
  assert(!ascolto_live_app_stop_session(&app));
  mic_pcm = read_f32_file(mic_path, &mic_count);
  sys_pcm = read_f32_file(sys_path, &sys_count);
  assert(mic_count == 2210 && sys_count == 2210);
  assert(pcm_region_has_signal(mic_pcm, 2210, 0, 100));
  assert(pcm_region_is_zero(mic_pcm, 2210, 100, 2200));
  assert(pcm_region_is_zero(sys_pcm, 2210, 100, 2200));
  assert(pcm_region_has_signal(mic_pcm, 2210, 2200, 2210));
  free(mic_pcm);
  free(sys_pcm);
  assert(pause_session_duration_ms(directory, boundary_session, state, sizeof(state)) == 138);

  /* Automatic call: pause keeps it open; the automatic end still closes it. */
  ascolto_live_app_set_auto_trigger(&app, true);
  ascolto_live_app_on_mic_hardware_change(&app, true, "Test microphone");
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_RECORDING && !snapshot.session_paused);
  int64_t automatic_session = app.files.database_session;
  attach_pause_capture(&app, directory, "automatic", mic_path, sizeof(mic_path),
                       sys_path, sizeof(sys_path));
  feed_pause_tone(&app, 440.0, 16000);
  [menu rebuildMenu];
  pauseItem = find_action(menu.statusMenu, @selector(onTogglePause:));
  assert(pauseItem && [pauseItem.title isEqual:@"Pausa"]);
  assert([NSApp sendAction:pauseItem.action to:pauseItem.target from:pauseItem]);
  pump_run_loop(1.0);
  feed_pause_tone(&app, 880.0, 16000);
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_RECORDING && snapshot.session_paused);
  /* Still open: pausing an automatic session never commits its end. */
  pause_session_duration_ms(directory, automatic_session, state, sizeof(state));
  assert(strcmp(state, "completed") != 0);
  /* Resume on the same call, then let the automatic call end close it while
   * paused. */
  [menu rebuildMenu];
  pauseItem = find_action(menu.statusMenu, @selector(onTogglePause:));
  assert(pauseItem && [pauseItem.title isEqual:@"Continua"]);
  assert([NSApp sendAction:pauseItem.action to:pauseItem.target from:pauseItem]);
  pump_run_loop(1.0);
  feed_pause_tone(&app, 660.0, 16000);
  [menu rebuildMenu];
  pauseItem = find_action(menu.statusMenu, @selector(onTogglePause:));
  assert(pauseItem && [pauseItem.title isEqual:@"Pausa"]);
  assert([NSApp sendAction:pauseItem.action to:pauseItem.target from:pauseItem]);
  pump_run_loop(1.0);
  ascolto_live_app_on_mic_hardware_change(&app, false, "Test microphone");
  ascolto_live_app_read_snapshot(&app, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_IDLE && !snapshot.session_paused);
  mic_pcm = read_f32_file(mic_path, &mic_count);
  sys_pcm = read_f32_file(sys_path, &sys_count);
  assert(mic_count == 48000 && sys_count == 48000);
  assert(pcm_region_has_signal(mic_pcm, 48000, 0, 16000));
  assert(pcm_region_is_zero(mic_pcm, 48000, 16000, 32000));
  assert(pcm_region_has_signal(mic_pcm, 48000, 32000, 48000));
  assert(pcm_region_is_zero(sys_pcm, 48000, 16000, 32000));
  free(mic_pcm);
  free(sys_pcm);
  assert(pause_session_duration_ms(directory, automatic_session, state, sizeof(state)) == 3000);
  assert(!strcmp(state, "completed"));

  [live hide];
  [live.panel close];
  [menu setValue:nil forKey:@"livePanel"];
  if (previousHideOnShare)
    [NSUserDefaults.standardUserDefaults setObject:previousHideOnShare forKey:@"livePanelHideOnShare"];
  else
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelHideOnShare"];
  ascolto_live_app_free(&app);

  /* A stored legacy monitoring pause no longer keeps automatic start off. */
  char stored_dir[] = "/tmp/ascolto-paused-preference-XXXXXX";
  assert(mkdtemp(stored_dir));
  char stored_config[600];
  snprintf(stored_config, sizeof(stored_config), "%s/config.json", stored_dir);
  file = fopen(stored_config, "w");
  assert(file);
  fprintf(file, "{\"auto_trigger_mic\":true,\"paused\":true,\"save_audio\":false,\"output_dir\":");
  ascolto_write_json_string(file, stored_dir);
  fprintf(file, "}");
  fclose(file);
  ascolto_live_app_t stored;
  assert(!ascolto_live_app_init(&stored, NULL, stored_config));
  ascolto_live_app_read_snapshot(&stored, &snapshot);
  assert(stored.config.paused && snapshot.state == ASCOLTO_STATE_IDLE &&
         !snapshot.session_paused);
  ascolto_live_app_on_mic_hardware_change(&stored, true, "Test microphone");
  ascolto_live_app_read_snapshot(&stored, &snapshot);
  assert(snapshot.state == ASCOLTO_STATE_RECORDING && !snapshot.session_paused);
  assert(!ascolto_live_app_stop_session(&stored));
  ascolto_live_app_free(&stored);
}

static void verify_menu_and_quit(AscoltoMenuController *controller,
                                 ascolto_live_app_t *app,
                                 NSString *previewsDirectory) {
  const char *previousLanguage = getenv("ASCOLTO_UI_LANGUAGE");
  char savedLanguage[16] = {0};
  if (previousLanguage)
    snprintf(savedLanguage, sizeof(savedLanguage), "%s", previousLanguage);
  setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
  AscoltoSetUILanguagePreference(@"it");

  [[NSFileManager defaultManager] createDirectoryAtPath:previewsDirectory
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];

  /* 1. Ready state */
  ascolto_config_t saved_config = app->config;
  app->state = ASCOLTO_STATE_IDLE;
  app->microphone_permission = ASCOLTO_PERMISSION_GRANTED;
  app->audio_capture_permission = ASCOLTO_PERMISSION_GRANTED;
  app->config.auto_trigger_mic = true;
  app->config.live_translation = false;
  ascolto_live_app_publish_snapshot(app);
  [controller rebuildMenu];

  NSMenuItem *startItem = find_action(controller.statusMenu, @selector(onToggleRecording:));
  assert(startItem != nil && [startItem.title isEqualToString:@"Avvia registrazione"]);
  assert([startItem.keyEquivalent isEqualToString:@"r"]);
  assert(startItem.keyEquivalentModifierMask & NSEventModifierFlagCommand);

  NSMenuItem *liveItem = find_action(controller.statusMenu, @selector(onToggleLiveTranslation:));
  assert(liveItem != nil && [liveItem.title isEqualToString:@"Traduci in italiano"]);
  assert([liveItem.keyEquivalent isEqualToString:@"l"]);
  assert(liveItem.keyEquivalentModifierMask & NSEventModifierFlagCommand);
  assert(!(liveItem.keyEquivalentModifierMask & NSEventModifierFlagOption));
  assert(liveItem.state == NSControlStateValueOff);

  NSMenuItem *openItem = find_action(controller.statusMenu, @selector(onOpenApp:));
  assert(openItem != nil && [openItem.title isEqualToString:@"Apri Ascolto"]);
  assert([openItem.keyEquivalent isEqualToString:@""]);

  NSMenuItem *settingsItem = find_action(controller.statusMenu, @selector(onSettings:));
  assert(settingsItem != nil && [settingsItem.title isEqualToString:@"Impostazioni…"]);
  assert([settingsItem.keyEquivalent isEqualToString:@","]);

  NSMenuItem *quitItem = find_action(controller.statusMenu, @selector(onQuit:));
  assert(quitItem != nil && [quitItem.title isEqualToString:@"Esci da Ascolto"]);
  assert([quitItem.keyEquivalent isEqualToString:@"q"]);

  /* Acceptance criterion 3: No global hotkeys - removed items verification */
  assert(!find_action(controller.statusMenu, @selector(onOpenLastTranscript:)));
  assert(!find_action(controller.statusMenu, @selector(onRunRecap:)));
  assert(!find_action(controller.statusMenu, @selector(onCancelLocalTranscription:)));
  assert(!find_action(controller.statusMenu, @selector(onActivity:)));

  render_menu_to_png(controller.statusMenu, previewsDirectory, @"10_Menu_bar_-_pronta.png");

  /* 2. Acceptance criterion 1: Missing required permission is the highlighted entry */
  /* Case A: System audio missing */
  app->audio_capture_permission = ASCOLTO_PERMISSION_NOT_DETERMINED;
  app->microphone_permission = ASCOLTO_PERMISSION_GRANTED;
  ascolto_live_app_publish_snapshot(app);
  [controller rebuildMenu];

  NSMenuItem *headerItem = controller.statusMenu.itemArray.firstObject;
  assert(headerItem && headerItem.view);
  assert(view_contains_text(headerItem.view, @"Setup incompleto"));
  assert(view_contains_text(headerItem.view, @"Registra solo il microfono"));

  NSMenuItem *missingSysItem = find_action(controller.statusMenu, @selector(onRequestSysAudioPermission:));
  assert(missingSysItem != nil && [missingSysItem.identifier isEqualToString:@"missingPermissionItem"]);
  assert(missingSysItem.view != nil);
  NSButton *missingSysBtn = (NSButton *)view_with_identifier(missingSysItem.view, @"missingPermissionButton");
  assert(missingSysBtn != nil && [missingSysBtn.attributedTitle.string containsString:@"Consenti audio di sistema"]);

  render_menu_to_png(controller.statusMenu, previewsDirectory, @"10_Menu_bar_-_setup_incompleto.png");

  /* Case B: Microphone missing */
  app->microphone_permission = ASCOLTO_PERMISSION_NOT_DETERMINED;
  ascolto_live_app_publish_snapshot(app);
  [controller rebuildMenu];
  NSMenuItem *missingMicItem = find_action(controller.statusMenu, @selector(onMicrophonePrivacy:));
  assert(missingMicItem != nil && [missingMicItem.identifier isEqualToString:@"missingPermissionItem"]);
  assert(missingMicItem.view != nil);
  NSButton *missingMicBtn = (NSButton *)view_with_identifier(missingMicItem.view, @"missingPermissionButton");
  assert(missingMicBtn != nil && [missingMicBtn.attributedTitle.string containsString:@"Consenti microfono"]);

  /* 3. Recording state */
  app->state = ASCOLTO_STATE_RECORDING;
  app->microphone_permission = ASCOLTO_PERMISSION_GRANTED;
  app->audio_capture_permission = ASCOLTO_PERMISSION_GRANTED;
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  app->session_start_epoch_s = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - 754.0; // 12:34
  snprintf(app->call_meta.calendar_title, sizeof(app->call_meta.calendar_title), "Design review");
  app->config.live_translation = true;
  ascolto_live_app_publish_snapshot(app);
  [controller rebuildMenu];

  headerItem = controller.statusMenu.itemArray.firstObject;
  assert(headerItem && headerItem.view);
  assert(view_contains_text(headerItem.view, @"In registrazione · 12:34"));
  assert(view_contains_text(headerItem.view, @"Design review"));

  NSMenuItem *pauseItem = find_action(controller.statusMenu, @selector(onTogglePause:));
  assert(pauseItem != nil && [pauseItem.title isEqualToString:@"Pausa"]);

  NSMenuItem *stopItem = find_action(controller.statusMenu, @selector(onStopRecording:));
  assert(stopItem != nil && [stopItem.title isEqualToString:@"Termina registrazione"]);
  assert([stopItem.keyEquivalent isEqualToString:@"r"]);

  liveItem = find_action(controller.statusMenu, @selector(onToggleLiveTranslation:));
  assert(liveItem != nil && liveItem.state == NSControlStateValueOn);
  assert([liveItem.keyEquivalent isEqualToString:@"l"]);
  assert(liveItem.keyEquivalentModifierMask & NSEventModifierFlagCommand);

  NSMenuItem *panelItem = find_action(controller.statusMenu, @selector(onShowLivePanel:));
  assert(panelItem != nil && [panelItem.title isEqualToString:@"Trascrizione live"]);
  assert([panelItem.keyEquivalent isEqualToString:@"l"]);
  assert((panelItem.keyEquivalentModifierMask & NSEventModifierFlagOption) &&
         (panelItem.keyEquivalentModifierMask & NSEventModifierFlagCommand));

  render_menu_to_png(controller.statusMenu, previewsDirectory, @"10_Menu_bar_-_in_registrazione.png");

  /* 4. Acceptance criterion 2: Cancel is default on quit; confirmed quit drains audio.
   * While recording, the first request is refused and asks instead. */
  assert([controller applicationShouldTerminate:NSApp] == NSTerminateCancel);
  assert(controller.quitConfirmPanel != nil && controller.quitConfirmationActive == YES);

  NSView *quitContent = controller.quitConfirmPanel.contentView;
  assert(quitContent != nil);
  assert(view_contains_text(quitContent, @"Stai registrando. Terminare e uscire?"));
  assert(view_contains_text(quitContent, @"«Design review» · 12:34"));
  /* An untitled call shows only its time, never a placeholder title. */
  assert(view_contains_text(quitContent, @"L’audio viene salvato prima di chiudere."));

  NSButton *cancelQuit = (NSButton *)view_with_identifier(quitContent, @"cancelQuit");
  NSButton *confirmQuit = (NSButton *)view_with_identifier(quitContent, @"confirmQuit");
  assert(cancelQuit != nil && confirmQuit != nil);
  assert([cancelQuit.title isEqualToString:@"Annulla"]);
  assert([confirmQuit.title isEqualToString:@"Termina ed esci"]);
  assert([cancelQuit.keyEquivalent isEqualToString:@"\r"]); /* Cancel is default! */

  /* Capture quit confirmation preview */
  [quitContent layoutSubtreeIfNeeded];
  NSBitmapImageRep *quitRep = [quitContent bitmapImageRepForCachingDisplayInRect:quitContent.bounds];
  [quitContent cacheDisplayInRect:quitContent.bounds toBitmapImageRep:quitRep];
  NSData *quitPNG = [quitRep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  assert(quitPNG && [quitPNG writeToFile:[previewsDirectory stringByAppendingPathComponent:@"10_Menu_bar_-_conferma_uscita.png"] atomically:YES]);

  /* Test Cancel behavior: quit cancelled, recording continues */
  [cancelQuit performClick:nil];
  pump_run_loop(0.1);
  assert(controller.quitConfirmationActive == NO);
  assert(app->state == ASCOLTO_STATE_RECORDING);

  /* Test Confirmed Quit behavior: drains audio before closing artifacts */
  [controller showQuitConfirmation];
  assert(controller.quitConfirmationActive == YES);
  confirmQuit = (NSButton *)view_with_identifier(controller.quitConfirmPanel.contentView, @"confirmQuit");
  __block NSApplicationTerminateReply reply = NSTerminateCancel;
  __weak id weakController = controller;
  controller.requestTermination = ^{ reply = [weakController applicationShouldTerminate:NSApp]; };
  [confirmQuit performClick:nil];
  pump_run_loop(0.2);
  assert(reply == NSTerminateLater);
  assert(controller.quitConfirmationActive == NO);
  assert(controller.terminationConfirmed == YES);
  dispatch_sync([controller valueForKey:@"sessionQueue"], ^{});
  [controller setValue:@NO forKey:@"terminationPending"];
  [controller setValue:@NO forKey:@"terminationConfirmed"];

  /* Clean up test state */
  app->state = ASCOLTO_STATE_IDLE;
  app->config = saved_config;
  ascolto_config_save(&app->config, NULL);
  ascolto_db_t *cfg_db = NULL;
  if (!ascolto_storage_open(app->config.config_path, &cfg_db)) {
    ascolto_storage_set(cfg_db, "auto_monitoring", saved_config.auto_trigger_mic ? "1" : "0");
    ascolto_storage_set(cfg_db, "save_audio", saved_config.save_audio ? "1" : "0");
    ascolto_db_close(cfg_db);
  }
  app->call_meta.calendar_title[0] = '\0';
  ascolto_live_app_publish_snapshot(app);
  [controller rebuildMenu];

  if (savedLanguage[0]) setenv("ASCOLTO_UI_LANGUAGE", savedLanguage, 1);
  else unsetenv("ASCOLTO_UI_LANGUAGE");
}

int main(int argc, const char **argv) {
  @autoreleasepool {
    /* Preview files are not source artifacts. */
    NSString *panelPreviews = @"build/panel-previews";
    NSString *menuPreviews = @"build/menu-previews";
    (void)argc; (void)argv;
    [[NSFileManager defaultManager] createDirectoryAtPath:panelPreviews
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    [[NSFileManager defaultManager] createDirectoryAtPath:menuPreviews
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    test_call_readiness();
    test_transcript_versions();
    test_detail_file_links();
    test_images_and_corrections();
    test_image_capture_window();
    test_notification_attachment_lifetime();
    puts("Transcript versions: a retranscribed call opens on its newest completed "
         "version and the menu switches back to the first transcription PASS");
    puts("Call readiness: the card reads In attesa di trascrizione, Trascrizione 42% and "
         "Compressione audio from the post-call job and the audio archive, and one "
         "notification says when the call is ready or its transcription failed PASS");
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
    /* Live correction is on by default and persists like the other live
     * preference: a saved off value reads back off. */
    {
      char correction_dir[] = "/tmp/ascolto-live-correction-XXXXXX";
      assert(mkdtemp(correction_dir));
      char correction_config[512];
      snprintf(correction_config, sizeof(correction_config), "%s/config.json", correction_dir);
      ascolto_config_t correction;
      ascolto_config_init_defaults(&correction);
      assert(correction.live_correction);
      assert(!ascolto_config_save(&correction, correction_config));
      ascolto_config_init_defaults(&correction);
      assert(!ascolto_config_load(&correction, correction_config));
      assert(correction.live_correction);
      correction.live_correction = false;
      assert(!ascolto_config_save(&correction, correction_config));
      ascolto_config_init_defaults(&correction);
      assert(!ascolto_config_load(&correction, correction_config));
      assert(!correction.live_correction);
      ascolto_db_t *correction_db = NULL;
      assert(!ascolto_storage_open(correction_config, &correction_db));
      assert(!ascolto_storage_get(correction_db, "live_correction", value, sizeof(value)) &&
             !strcmp(value, "0"));
      ascolto_db_close(correction_db);
    }
    int64_t version_session = 0;
    int64_t week_session = 0;
    for (int launch = 0; launch < 2; launch++) {
      ascolto_live_app_t app;
      assert(!ascolto_live_app_init(&app, NULL, config));
      if (!launch) version_session = seed_calls(directory, &week_session);
      assert(version_session > 0);
      ascolto_live_snapshot_t snapshot;
      ascolto_live_app_read_snapshot(&app, &snapshot);
      /* Both legacy cloud preferences load off, in the UI snapshot and on
       * disk, while every other preference keeps its value. */
      assert(!app.config.cloud_recap && !app.config.recap_tts);
      assert(!snapshot.config.cloud_recap && !snapshot.config.recap_tts);
      assert(!app.config.auto_trigger_mic && !app.config.save_audio);
      assert(app.config.live_correction);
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
      AscoltoSetUILanguagePreference(@"it");
      AscoltoMenuController *controller = [[AscoltoMenuController alloc] init];
      controller.app = &app;
      controller.statusMenu =
          [[NSMenu alloc] initWithTitle:@"History regression"];
      controller.statusMenu.autoenablesItems = NO;
      [controller rebuildMenu];
      NSMenuItem *start =
          find_action(controller.statusMenu, @selector(onToggleRecording:));
      NSMenuItem *settings =
          find_action(controller.statusMenu, @selector(onSettings:));
      assert(start && start.enabled && settings && settings.enabled);
      assert(!find_action(controller.statusMenu, @selector(onOpenLastTranscript:)));
      assert(!find_action(controller.statusMenu, @selector(onRunRecap:)));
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

      /* The menu action opens the two-destination window on Call. */
      [mainWindow setValue:@YES forKey:@"busy"];
      [controller performSelector:@selector(onOpenApp:) withObject:nil];
      assert([[mainWindow valueForKey:@"category"] isEqual:@"Call"]);
      AscoltoCallsViewController *calls = [mainWindow valueForKey:@"calls"];
      assert(calls.view.window == original);
      NSArray *identifiers = [[mainWindow valueForKey:@"navigationButtons"] valueForKey:@"identifier"];
      assert(![identifiers containsObject:@"Home"]);
      assert([identifiers containsObject:@"Call"] && [identifiers containsObject:@"Settings"]);
      pump_run_loop(0.6);

      /* One card per call, grouped by day. */
      sqlite3 *db = open_database(directory);
      int parents = scalar(db,
          "SELECT count(*) FROM sessions WHERE CASE WHEN json_valid(metadata_json) THEN "
          "json_extract(metadata_json,'$.native_transcription_source_session') END IS NULL");
      int versions = scalar(db,
          "SELECT count(*) FROM sessions WHERE CASE WHEN json_valid(metadata_json) THEN "
          "json_extract(metadata_json,'$.native_transcription_source_session') END IS NOT NULL");
      sqlite3_close(db);
      assert(versions == 1);
      NSArray<NSView*> *entries = list_entries(calls);
      NSArray<NSView*> *cards = call_cards(calls);
      assert((int)cards.count == parents);
      BOOL version_visible = NO;
      for (NSView *card in cards)
        if ([card.identifier isEqual:[NSString stringWithFormat:@"call:%lld", (long long)version_session]]) version_visible = YES;
      assert(!version_visible);
      NSArray<NSString*> *groupIdentifiers = [entries valueForKey:@"identifier"];
      assert([groupIdentifiers containsObject:@"group:today"]);
      assert([groupIdentifiers containsObject:@"group:yesterday"]);
      BOOL audioOnly = NO;
      for (NSView *card in call_cards(calls))
        if (view_contains_text(card, @"Solo audio")) audioOnly = YES;
      assert(audioOnly);
      if (week_session > 0) {
        assert([groupIdentifiers containsObject:@"group:week"]);
        BOOL weekTitle = NO;
        for (NSView *entry in entries)
          if ([entry.identifier isEqual:@"group:week"]) assert(view_contains_text(entry, @"Questa settimana"));
        for (NSView *card in call_cards(calls))
          if ([card.accessibilityLabel isEqual:@"Pianificazione del rilascio beta e piano di rollback"])
            weekTitle = YES;
        assert(weekTitle && view_contains_text(entries.firstObject, @"Oggi"));
      }
      assert([groupIdentifiers containsObject:@"group:2026-10-05"]);
      assert([entries.firstObject.identifier isEqual:@"group:today"]);
      assert(view_contains_text(entries.firstObject, @"Oggi"));
      NSInteger sameDayCards = 0;
      BOOL inSameDay = NO;
      for (NSView *entry in entries) {
        if ([entry.identifier hasPrefix:@"group:"]) inSameDay = [entry.identifier isEqual:@"group:2026-10-05"];
        else if (inSameDay && [entry.identifier hasPrefix:@"call:"]) sameDayCards++;
      }
      assert(sameDayCards == 2);

      /* Search covers title, date and transcript text, including versions. */
      search_calls(calls, @"Design");
      assert(call_cards(calls).count == 1);
      assert([call_cards(calls).firstObject.accessibilityLabel isEqual:@"Design review"]);
      search_calls(calls, @"budget");
      assert(call_cards(calls).count == 1);
      assert([call_cards(calls).firstObject.accessibilityLabel isEqual:@"Design review"]);
      search_calls(calls, @"versione riveduta");
      assert(call_cards(calls).count == 1);
      assert([call_cards(calls).firstObject.accessibilityLabel isEqual:@"Design review"]);
      NSView *matchedCard = call_cards(calls).firstObject;
      NSClickGestureRecognizer *openMatch = (NSClickGestureRecognizer *)matchedCard.gestureRecognizers.firstObject;
      [NSApp sendAction:openMatch.action to:openMatch.target from:matchedCard];
      pump_run_loop(.3);
      NSView *matchDetail = [calls valueForKey:@"detailContainer"];
      assert(view_has_text(matchDetail, @"Questa è la versione riveduta del testo."));
      NSPopUpButton *versionsMenu = (NSPopUpButton *)view_with_identifier(matchDetail, @"transcriptVersion");
      assert(versionsMenu.numberOfItems == 2 && [versionsMenu.selectedItem.representedObject longLongValue] == version_session);
      [versionsMenu selectItemAtIndex:0];
      [NSApp sendAction:versionsMenu.action to:versionsMenu.target from:versionsMenu];
      pump_run_loop(.3);
      assert(view_has_text(matchDetail, @"Parliamo del budget per il lancio."));
      click_tab(matchDetail, @"detailBack");
      NSDateComponents *day = [[NSDateComponents alloc] init];
      day.year = 2026; day.month = 10; day.day = 5; day.hour = 12;
      NSDate *octoberFifth = [NSCalendar.currentCalendar dateFromComponents:day];
      NSDateFormatter *shortDate = [NSDateFormatter new];
      shortDate.dateStyle = NSDateFormatterShortStyle;
      shortDate.timeStyle = NSDateFormatterNoStyle;
      search_calls(calls, [shortDate stringFromDate:octoberFifth]);
      assert(call_cards(calls).count == 2);
      NSDateFormatter *medium = [NSDateFormatter new];
      medium.dateStyle = NSDateFormatterMediumStyle;
      medium.timeStyle = NSDateFormatterNoStyle;
      search_calls(calls, [medium stringFromDate:octoberFifth]);
      assert(call_cards(calls).count >= 2);
      search_calls(calls, @"nessuna call con questo testo");
      assert(list_entries(calls).count == 1);
      assert([list_entries(calls).firstObject.identifier isEqual:@"callListEmpty"]);
      search_calls(calls, @"");

      /* Italian copy says "riassunto", never "recap". */
      NSView *designCard = nil;
      for (NSView *card in call_cards(calls))
        if ([card.accessibilityLabel isEqual:@"Design review"]) designCard = card;
      assert(designCard && view_contains_text(designCard, @"Riassunto pronto"));
      assert(!view_contains_text(designCard, @"Recap"));
      for (NSView *card in call_cards(calls)) assert(!view_contains_text(card, @"Recap"));

      /* The real Call screen in Italian with the fixture calls, composed from
       * the sidebar and page caches (AppKit does not cache an off-screen
       * content view). */
      if (!launch) {
        NSString *previewDirectory = @"build/history-previews";
        [[NSFileManager defaultManager] createDirectoryAtPath:previewDirectory
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        /* Permission substitute for the reference screen: microphone granted,
         * call audio still missing, so banner and badge match the design. */
        pthread_mutex_lock(&app.snapshot_lock);
        app.snapshot.microphone_permission = ASCOLTO_PERMISSION_GRANTED;
        app.snapshot.audio_capture_permission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        pthread_mutex_unlock(&app.snapshot_lock);
        [mainWindow refreshNativeValues];
        /* The v2 reference is light only; dark appearance is not designed. */
        original.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        [original.appearance performAsCurrentDrawingAppearance:^{
          [original setContentSize:NSMakeSize(1080, 720)];
          [mainWindow layoutSharedWindow];
          [original.contentView layoutSubtreeIfNeeded];
          [calls.view layoutSubtreeIfNeeded];
          [original displayIfNeeded];
          NSData *png = shared_window_png(mainWindow);
          assert(png.length > 0 && NSWidth(calls.view.bounds) > 800 &&
                 NSHeight(calls.view.bounds) > 650);
          NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:png];
          assert(bitmap.pixelsWide == 1080 && bitmap.pixelsHigh == 720);
          NSColor *background = [[bitmap colorAtX:700 y:710] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
          assert(background.redComponent > 0.9 && background.greenComponent > 0.9 &&
                 background.blueComponent > 0.85);
          NSString *path = [previewDirectory stringByAppendingPathComponent:@"call-list.png"];
          assert([png writeToFile:path atomically:YES]);
        }];
      }
      /* Ticket 04: the call detail opened from the real list on the second
       * launch, with its own today fixture so header, files and language are
       * deterministic. Its transcript is newer than the imported archive
       * shortcut, so it is seeded only after that assertion ran. */
      if (launch) {
        NSString *previewDirectory = @"build/history-previews";
        [[NSFileManager defaultManager] createDirectoryAtPath:previewDirectory
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        /* Permission substitute: this screen is the configured state. */
        pthread_mutex_lock(&app.snapshot_lock);
        app.snapshot.microphone_permission = ASCOLTO_PERMISSION_GRANTED;
        app.snapshot.audio_capture_permission = ASCOLTO_PERMISSION_GRANTED;
        pthread_mutex_unlock(&app.snapshot_lock);
        [mainWindow refreshNativeValues];
        int64_t files_session = 0;
        int64_t detail_session = seed_detail_call(directory, &files_session);
        /* Ticket 13's own call: a transcript taller than its pane. */
        int64_t player_session = seed_player_call(directory);
        int64_t simultaneous_session = seed_simultaneous_call(directory);
        /* Ticket 06's translated call and its microphone-only companion. */
        int64_t mic_session = 0;
        int64_t translation_session = seed_translation_call(directory, &mic_session);
        /* Ticket 07's call with one local retranscription version. */
        int64_t delete_version = 0;
        int64_t delete_session = seed_delete_call(directory, &delete_version);
        [calls reload];
        pump_run_loop(0.8);
        original.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        [original setContentSize:NSMakeSize(1080, 720)];
        /* Addresses of the loop locals must not be taken inside the block: it
         * would capture a copy of the app state. */
        ascolto_live_app_t *liveApp = &app;
        const char *archiveDirectory = directory;
        [original.appearance performAsCurrentDrawingAppearance:^{
          /* Ticket 03: the call being recorded, first in the list. */
          if (history_check_enabled("recording_card")) verify_recording_card(mainWindow, calls, previewDirectory, liveApp, detail_session);
          if (history_check_enabled("call_detail")) verify_call_detail(mainWindow, calls, previewDirectory, detail_session, files_session);
          /* Ticket 13: audio player, highlight follow and the way back. */
          if (history_check_enabled("audio_player")) verify_audio_player(mainWindow, calls, previewDirectory, detail_session, player_session);
          if (history_check_enabled("simultaneous_turns")) verify_simultaneous_turns(calls, simultaneous_session);
          /* Ticket 06: translation in the Transcript tab. */
          if (history_check_enabled("translation_tab")) verify_translation_tab(mainWindow, calls, previewDirectory, translation_session,
                                 mic_session, detail_session);
          /* Ticket 07: rename in place and delete through the Trash. */
          if (history_check_enabled("rename_and_delete")) verify_rename_and_delete(mainWindow, calls, previewDirectory, liveApp, archiveDirectory,
                                   detail_session, delete_session, delete_version);
          /* Ticket 22: local re-transcription and the header's overflow menu. */
          if (history_check_enabled("retranscription_and_menu")) verify_retranscription_and_menu(mainWindow, calls, previewDirectory, detail_session,
                                          files_session, archiveDirectory, liveApp->local_models);
          /* Ticket 14: rename and merge speakers through the transcript. */
          if (history_check_enabled("speaker_rename")) verify_speaker_rename(mainWindow, calls, previewDirectory, archiveDirectory,
                                detail_session);
          /* Ticket 15: cloud retranscription of this call, confirmed first. */
          if (history_check_enabled("cloud_retranscription")) verify_cloud_retranscription(mainWindow, calls, previewDirectory, archiveDirectory,
                                       detail_session, files_session, translation_session);
          /* Ticket 09: in-app folder import action and summary sheet (mocked worker). */
          if (history_check_enabled("import_folder")) verify_import_folder(mainWindow, calls, previewDirectory, archiveDirectory);
        }];
        if (history_check_enabled("delete_flat_legacy")) verify_delete_flat_legacy(directory);
        if (history_check_enabled("delete_shared_root")) verify_delete_shared_root(directory);
        if (history_check_enabled("delete_call_with_images")) verify_delete_call_with_images(directory);
        if (history_check_enabled("delete_restores_on_failure")) verify_delete_restores_on_failure(directory);
        if (history_check_enabled("pending_trash_recovery")) verify_pending_trash_recovery(directory);
        if (history_check_enabled("delete_busy_family")) verify_delete_busy_family(directory);
        if (history_check_enabled("long_live_file")) verify_long_live_file(directory);
        if (history_check_enabled("archive_pages")) verify_archive_pages(calls, directory);
        /* Ticket 06: each runtime records where it sat on the recording. */
        if (history_check_enabled("live_translation_offset")) verify_live_translation_offset(&app, directory);
      }
      AscoltoSetUILanguagePreference(@"system");
      [mainWindow stopActivityRefresh];
      [mainWindow cancelWorker];
      [original close];
      controller.app = &app;
      if (!launch) {
        if (history_check_enabled("live_panel")) verify_live_panel(controller, &app, panelPreviews);
        if (history_check_enabled("live_panel_search")) verify_live_panel_search(controller, &app, panelPreviews);
        if (history_check_enabled("onboarding")) verify_onboarding(controller, mainWindow, &app, @"build/onboarding-previews");
        if (history_check_enabled("menu_and_quit")) verify_menu_and_quit(controller, &app, menuPreviews);
        if (history_check_enabled("recording_pause")) verify_recording_pause(panelPreviews, menuPreviews);
      }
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
         "zero; "
         "Call list groups one card per call, search covers title/date/transcript "
         "and Italian copy says riassunto; "
         "build/history-previews/call-list.png written in light Italian appearance");
    puts("Recording card: the running call is the first card under Oggi with "
         "In registrazione and the elapsed time, search keeps it visible, pause "
         "acts at once and stop reads Termina? until the second click, then the "
         "call returns as a normal archive row; its detail opens on the live "
         "transcript note, shows live turns as they arrive and keeps Pause "
         "(Pausa/Continua) and Stop (Termina? on the card too) in its header "
         "until the call ends PASS; "
         "build/history-previews/recording-card{-stop,-live}.png written");
    puts("Recording pause: the menu, card and live panel agree on In pausa, "
         "pause/resume/stop keep the same call in manual and automatic sessions, "
         "the automatic call end still closes it, and synthetic paused audio "
         "reaches only equal-duration silence in the pending buffer, chunker "
         "and raw files while the duration is preserved PASS; "
         "build/history-previews/recording-card-paused.png, "
         "build/menu-previews/10_Menu_bar_-_in_pausa.png and "
         "build/panel-previews/paused.png written");
    puts("Call detail: header date/time/duration/participants/language, "
         "Riassunto, Attività row states, only saved files listed and guarded "
         "summary regeneration PASS");
    puts("Transcript tab: canonical turns in time order with one colour per "
         "speaker shared with Dettagli, and Audio non conservato without audio "
         "or cloud controls PASS; build/history-previews/call-detail-transcript"
         "(-no-audio).png written");
    puts("Audio player: clicking a turn seeks and plays it, the playing turn "
         "is highlighted and kept in view, scrolling away stops the follow and "
         "\"Torna al punto in ascolto\" returns PASS; build/history-previews/"
         "call-detail-transcript-playing.png and -scrolled.png written");
    puts("Transcript translation: Originale/Entrambi/Italiano only for a "
         "translated call, the Italian under the original, compact "
         "single-language turns and the approved Others pairing rule with the "
         "runtime's recording offset PASS; build/history-previews/"
         "call-detail-transcript-{original,both,italian,mic-turn}.png written");
    puts("Local re-transcription: the header menu copies diagnostics from every "
         "tab with a self-removing confirmation, and Ritrascrivi sul Mac / "
         "Riprova run the real enqueue into a queued version while the previous "
         "transcript, audio and saved model stay unchanged; the queued, running "
         "and failed rows match the boards and a call without audio has no "
         "action PASS; build/history-previews/call-detail-{more-menu,"
         "retranscription,activity-queued,activity-failed,"
         "diagnostics-copied}.png written");
    puts("Speaker rename: a clicked name opens the calendar's suggestions, "
         "Return renames it on every turn and in Dettagli with one shared "
         "colour, a participant in Dettagli opens the same editor, and giving "
         "another speaker's name merges them while all five utterances stay; "
         "the archive keeps every change across a reopen PASS; "
         "build/history-previews/call-detail-{speaker-rename,speaker-merged,"
         "participant-rename}.png written");
    puts("Cloud retranscription: Ritrascrivi nel cloud appears only with cloud "
         "transcription enabled and kept audio, its confirmation names the "
         "audio, the provider and the model, Annulla sends nothing, and a "
         "finished run lands on the same call without a second row PASS; "
         "build/history-previews/call-detail-transcript-cloud{-confirmation,"
         "-result}.png written");
    puts("Rename and delete: Return saves the title, Escape and an empty title "
         "restore the previous one, delete confirms, drops the call with its "
         "retranscription versions and leaves their files in the Trash, and the "
         "call being recorded has no delete action PASS; "
         "build/history-previews/call-detail-{rename,delete}.png written");
    puts("Live panel: Altri, large translation, follow/return, missing "
         "language settings link and passive focus PASS");
    puts("Live panel search: magnifier focus hand-off, count/arrows over "
         "translation and original, paused auto-follow, Escape/close PASS; "
         "build/panel-previews/search.png written");
    puts("Onboarding: 3-step wizard (welcome, permissions with system-audio consequence, live translation), AI and ready steps gone, and reopened from General PASS; build/onboarding-previews/ written");
    puts("Menu bar and quit: clean 280px menu with status dot, missing required "
         "permission highlighted entry, ⌘L/⌥⌘L translation actions, quit confirmation "
         "card with Cancel default and audio drain PASS; build/menu-previews/ written");
    puts("Folder import: Call list header action, busy state, mocked completion summary "
         "and failed details sheet (IT/EN) PASS; build/history-previews/call-list-import-summary.png written");
  }
  return 0;
}
