#import <Cocoa/Cocoa.h>
#import "../src/macos/settings.h"
#import "../src/macos/live_panel.h"
#import "../src/macos/theme.h"
#include <math.h>
#include "ascolto.h"
#include "ascolto/local_stt.h"

@interface AscoltoSettingsWindow (PreviewTesting)
- (void)buildPage;
@end

@interface SettingsPreviewTarget : NSObject
@property NSString* liveCorrection;
@end
@implementation SettingsPreviewTarget
- (void)onToggleAutoTrigger:(id)sender { (void)sender; }
- (void)onToggleLiveCorrection:(NSSwitch*)sender {
    self.liveCorrection = sender.state == NSControlStateValueOn ? @"on" : @"off";
}
@end

static BOOL gAudioPermissionChecking = NO;
static void verifySignInButton(AscoltoSettingsWindow *controller, NSString *directory, NSString *theme) {
    NSButton *button = [controller valueForKey:@"connect"];
    NSCAssert([button.title isEqual:@"Continue with ChatGPT"] && button.image, @"Sign-in must retain its accessible title and official logo");
    NSCAssert(button.action == NSSelectorFromString(@"signIn:"), @"Sign-in action must remain attached");
    for (NSNumber *key in @[@YES, @NO]) {
        if (key.boolValue) [controller.window makeKeyAndOrderFront:nil];
        else [controller.window resignKeyWindow];
        for (NSNumber *enabled in @[@YES, @NO]) {
            button.enabled = enabled.boolValue;
            [button setNeedsDisplay:YES]; [controller.window displayIfNeeded];
            NSBitmapImageRep *rep = [button bitmapImageRepForCachingDisplayInRect:button.bounds];
            [button cacheDisplayInRect:button.bounds toBitmapImageRep:rep];
            NSUInteger foreground = 0, background = 0;
            for (NSInteger y = 0; y < rep.pixelsHigh; y++) for (NSInteger x = 0; x < rep.pixelsWide; x++) {
                NSColor *pixel = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                CGFloat r = pixel.redComponent, g = pixel.greenComponent, b = pixel.blueComponent;
                if (r > 0.35 && g > 0.35 && b > 0.35 && fabs(r-g) < 0.03 && fabs(g-b) < 0.03) foreground++;
                if (r < 0.1 && g < 0.1 && b < 0.1) background++;
            }
            NSCAssert(foreground > 100 && background > 500, @"Text and logo must remain visible against black in every window/control state");
            NSString *name = [NSString stringWithFormat:@"chatgpt-%@-%@-%@.png", theme, key.boolValue ? @"key" : @"inactive", enabled.boolValue ? @"enabled" : @"disabled"];
            [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES];
        }
    }
    button.enabled = YES;
}

/* AppKit does not cache the full-size content view of an off-screen window, so
 * compose the sidebar and the whole page from their own caches. */
static NSData *windowPNG(AscoltoSettingsWindow *controller) {
    NSView *sidebar = [controller valueForKey:@"sidebar"], *page = [controller valueForKey:@"page"];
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
    NSWindow *sheet = controller.window.attachedSheet;
    if (sheet && sheet.contentView) {
        NSView *sheetView = sheet.contentView;
        [sheetView layoutSubtreeIfNeeded];
        [sheetView displayIfNeeded];
        NSBitmapImageRep *sheetRep = [sheetView bitmapImageRepForCachingDisplayInRect:sheetView.bounds];
        [sheetView cacheDisplayInRect:sheetView.bounds toBitmapImageRep:sheetRep];
        [[NSColor colorWithCalibratedWhite:0 alpha:0.35] setFill];
        NSRectFillUsingOperation(NSMakeRect(0, 0, size.width, size.height), NSCompositingOperationSourceOver);
        CGFloat sheetX = round((size.width - NSWidth(sheetView.bounds)) / 2.0);
        CGFloat sheetY = size.height - NSHeight(sheetView.bounds) - 72.0;
        if (NSHeight(sheetView.bounds) < 300) sheetY = round((size.height - NSHeight(sheetView.bounds)) / 2.0);
        else if (sheetY < 20) sheetY = round((size.height - NSHeight(sheetView.bounds)) / 2.0);
        [sheetRep drawInRect:NSMakeRect(sheetX, sheetY, NSWidth(sheetView.bounds), NSHeight(sheetView.bounds))
                    fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }
    [NSGraphicsContext restoreGraphicsState];
    return [out representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

static BOOL containsLabel(NSView *view, NSString *text) {
    if ([view isKindOfClass:NSTextField.class] && [[(NSTextField *)view stringValue] containsString:text]) return YES;
    if ([view isKindOfClass:NSButton.class] && [[(NSButton *)view title] containsString:text]) return YES;
    if ([view isKindOfClass:NSSegmentedControl.class]) {
        NSSegmentedControl *seg = (NSSegmentedControl *)view;
        for (NSInteger i = 0; i < seg.segmentCount; i++) {
            if ([[seg labelForSegment:i] containsString:text]) return YES;
        }
    }
    for (NSView *child in view.subviews) if (containsLabel(child, text)) return YES;
    return NO;
}

static NSArray<NSView *> *allViews(NSView *root) {
    NSMutableArray *views = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        NSView *view = stack.lastObject;
        [stack removeLastObject];
        [views addObject:view];
        for (NSView *child in view.subviews) [stack addObject:child];
    }
    return views;
}

static NSView *viewWithIdentifier(NSView *root, NSString *identifier) {
    if (!root) return nil;
    if (root.window.attachedSheet && root.window.attachedSheet.contentView) {
        for (NSView *view in allViews(root.window.attachedSheet.contentView))
            if ([view.identifier isEqual:identifier]) return view;
    }
    for (NSView *view in allViews(root)) if ([view.identifier isEqual:identifier]) return view;
    return nil;
}

static BOOL viewHasBackLink(NSView *root) {
    for (NSView *view in allViews(root)) {
        if (![view isKindOfClass:NSButton.class]) continue;
        NSString *title = [(NSButton *)view title];
        if ([title isEqual:@"Back"] || [title isEqual:@"Indietro"] || [title hasPrefix:@"‹"]) return YES;
    }
    return NO;
}

static BOOL viewHasLegacyControls(NSView *root) {
    NSSet *legacyActions = [NSSet setWithArray:@[@"onToggleCloudRecap:", @"onToggleRecapTTS:", @"onRunLegacyRecap:"]];
    for (NSView *view in allViews(root)) {
        if ([view isKindOfClass:NSButton.class]) {
            NSButton *button = (NSButton *)view;
            if ([button.title.lowercaseString containsString:@"legacy"]) return YES;
            if ([legacyActions containsObject:NSStringFromSelector(button.action)]) return YES;
        }
        if ([view isKindOfClass:NSTextField.class] &&
            [[(NSTextField *)view stringValue].lowercaseString containsString:@"legacy"]) return YES;
    }
    return NO;
}

/* Required permissions are the two capture grants; the page status text and
 * the sidebar badge must agree on how many are still missing. */
static NSInteger missingRequiredPermissions(AscoltoSettingsWindow *controller) {
    NSView *page = [controller valueForKey:@"page"];
    NSInteger missing = 0;
    for (NSString *key in @[@"microphonePermission", @"audioCapturePermission"]) {
        NSTextField *status = (NSTextField *)viewWithIdentifier(page, [@"permissionStatus:" stringByAppendingString:key]);
        if (![status.stringValue isEqual:@"Concesso"]) missing++;
    }
    return missing;
}

static NSInteger badgePermissionCount(AscoltoSettingsWindow *controller) {
    NSView *badge = [controller valueForKey:@"settingsBadge"];
    NSTextField *count = [controller valueForKey:@"settingsBadgeCount"];
    return badge.hidden ? 0 : count.integerValue;
}

static BOOL viewMentionsLatestSession(NSView *root) {
    for (NSView *view in allViews(root)) {
        NSString *text = nil;
        if ([view isKindOfClass:NSTextField.class]) text = [(NSTextField *)view stringValue];
        if ([view isKindOfClass:NSButton.class]) text = [(NSButton *)view title];
        NSString *lower = text.lowercaseString;
        if ([lower containsString:@"latest"] || [lower containsString:@"ultim"]) return YES;
    }
    return NO;
}

/* Advanced holds keywords and two rare pages. Cloud transcription only offers
 * the automatic switch once a model is chosen and upload is allowed; every
 * Settings page configures instead of acting on the latest session. */
static void verifyAdvancedSettings(AscoltoSettingsWindow *controller, NSString *directory,
                                   void (^setQueue)(NSDictionary*), NSString* (^lastAction)(void),
                                   NSInteger (^lastJob)(void)) {
    NSDictionary *fixture = [controller valueForKey:@"settings"];
    NSArray *navigation = [controller valueForKey:@"navigationButtons"];
    NSView *page = [controller valueForKey:@"page"];
    NSStackView *pageNavigation = [controller valueForKey:@"pageNavigation"];

    controller.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
    AscoltoSetUILanguagePreference(@"system");
    NSMutableDictionary *withKeywords = [fixture mutableCopy];
    withKeywords[@"keywords"] = @"rollback, Whistle";
    [controller setValue:withKeywords forKey:@"settings"];
    [controller setValue:@"Advanced" forKey:@"category"];
    [controller setValue:nil forKey:@"advancedPage"];
    [controller buildPage];
    [controller.window makeKeyAndOrderFront:nil];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    NSCAssert([[[navigation lastObject] identifier] isEqual:@"Advanced"], @"Advanced is the last settings page");
    NSCAssert(!pageNavigation.hidden, @"Advanced stays a settings page indented under Settings");
    NSCAssert(!viewHasBackLink(page), @"Advanced has no back link");
    NSCAssert(containsLabel(page, @"Avanzate") && containsLabel(page, @"Parole chiave") &&
              containsLabel(page, @"Trascrizione cloud") && containsLabel(page, @"Attività e diagnostica"),
              @"Advanced holds keywords and the two subpages");
    NSTextField *keywords = (NSTextField *)viewWithIdentifier(page, @"keywords");
    NSCAssert([keywords.stringValue isEqual:@"rollback, Whistle"], @"Advanced shows the saved keywords");
    NSCAssert([keywords.placeholderString isEqual:@"Es. Ascolto, rollback, Whistle"], @"Keywords explain their format");
    NSButton *save = (NSButton *)viewWithIdentifier(page, @"saveKeywords");
    NSCAssert(save && save.action == NSSelectorFromString(@"saveKeywords:") && save.accessibilityLabel.length,
              @"Keywords can be saved from Advanced");
    NSButton *cloudRow = (NSButton *)viewWithIdentifier(page, @"advancedCloud");
    NSButton *activityRow = (NSButton *)viewWithIdentifier(page, @"advancedActivity");
    NSCAssert(cloudRow && activityRow, @"Both Advanced rows open a subpage");
    NSCAssert(cloudRow.toolTip.length && cloudRow.accessibilityLabel.length &&
              activityRow.toolTip.length && activityRow.accessibilityLabel.length,
              @"The whole-row controls are labelled for VoiceOver");
    NSString *advancedPNG = [directory stringByAppendingPathComponent:@"settings-it-advanced.png"];
    NSCAssert([windowPNG(controller) writeToFile:advancedPNG atomically:YES], @"Italian Advanced preview must render");

    /* The cloud row opens a breadcrumbed subpage while Avanzate stays selected. */
    [cloudRow performClick:nil];
    NSCAssert([[controller valueForKey:@"advancedPage"] isEqual:@"Cloud transcription"], @"The cloud row opens Cloud transcription");
    NSCAssert([[controller valueForKey:@"category"] isEqual:@"Advanced"], @"Subpages keep Advanced selected in the sidebar");
    NSCAssert(containsLabel(page, @"Avanzate › Trascrizione cloud"), @"Cloud transcription has a breadcrumb");
    NSCAssert(!viewHasBackLink(page), @"Subpages use breadcrumbs, not a back link");
    NSPopUpButton *model = (NSPopUpButton *)viewWithIdentifier(page, @"cloudTranscriptionModel");
    NSCAssert(model.numberOfItems == 2 && [model.itemArray.firstObject.title isEqual:@"Nessuno"],
              @"A missing model reads as none");
    NSButton *automatic = (NSButton *)[controller valueForKey:@"autoTranscription"];
    NSCAssert(automatic && automatic.state == NSControlStateValueOff,
              @"A model and upload consent reveal the automatic switch, still off");
    NSString *cloudPNG = [directory stringByAppendingPathComponent:@"settings-it-advanced-cloud.png"];
    NSCAssert([windowPNG(controller) writeToFile:cloudPNG atomically:YES], @"Italian Cloud transcription preview must render");

    /* Neither a missing model nor a missing upload consent shows the switch. */
    for (NSDictionary *state in @[@{@"model": @"", @"enabled": @NO, @"cloud_audio_opt_in": @YES},
                                  @{@"model": @"fixture-stt", @"enabled": @YES, @"cloud_audio_opt_in": @NO}]) {
        NSMutableDictionary *copy = [withKeywords mutableCopy];
        copy[@"transcription"] = state;
        [controller setValue:copy forKey:@"settings"];
        [controller setValue:@"Advanced" forKey:@"category"];
        [controller setValue:@"Cloud transcription" forKey:@"advancedPage"];
        [controller buildPage];
        NSCAssert([controller valueForKey:@"autoTranscription"] == nil,
                  @"Automatic cloud transcription appears only after a model and upload consent");
        NSCAssert(!containsLabel(page, @"Trascrizione automatica"), @"The automatic row is removed, not greyed out");
    }

    /* With both in place the saved automatic choice is shown as on. */
    NSMutableDictionary *enabled = [withKeywords mutableCopy];
    enabled[@"transcription"] = @{@"model": @"fixture-stt", @"enabled": @YES, @"cloud_audio_opt_in": @YES};
    [controller setValue:enabled forKey:@"settings"];
    [controller setValue:@"Advanced" forKey:@"category"];
    [controller setValue:nil forKey:@"advancedPage"];
    [controller buildPage];
    NSCAssert(containsLabel(page, @"Attiva"), @"Advanced shows the cloud state: active");
    [controller setValue:@"Cloud transcription" forKey:@"advancedPage"];
    [controller buildPage];
    automatic = (NSButton *)[controller valueForKey:@"autoTranscription"];
    NSCAssert(automatic && automatic.state == NSControlStateValueOn,
              @"The saved automatic transcription choice is shown only when it can run");

    /* Activity and diagnostics for all calls lives in the second subpage. */
    [controller setValue:@"Advanced" forKey:@"category"];
    [controller setValue:@"Activity & diagnostics" forKey:@"advancedPage"];
    setQueue(@{@"processing": @YES, @"queued": @0, @"failed": @1, @"model": @"whisper-turbo", @"error": @"",
        @"cancel": @12, @"retry": @0, @"progress": @42.0});
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];
    NSCAssert(containsLabel(page, @"Avanzate › Attività e diagnostica"), @"Activity has a breadcrumb");
    /* The local queue loses its menu entry, so its recovery lives here. */
    NSCAssert(containsLabel(page, @"Trascrizione locale") && containsLabel(page, @"In corso · 42% · whisper-turbo"),
              @"Advanced shows the local transcription state and progress");
    NSButton *cancelQueue = (NSButton *)viewWithIdentifier(page, @"localQueueCancel");
    NSButton *resumeQueue = (NSButton *)viewWithIdentifier(page, @"localQueueResume");
    NSCAssert(cancelQueue && cancelQueue.enabled && cancelQueue.accessibilityLabel.length,
              @"A running local transcription can be cancelled here");
    NSCAssert(resumeQueue && !resumeQueue.enabled, @"Resume waits for a failed job");
    [cancelQueue performClick:nil];
    NSCAssert([lastAction() isEqual:@"cancel"] && lastJob() == 12,
              @"Cancel carries the running job id to the local queue");
    setQueue(@{@"processing": @NO, @"queued": @0, @"failed": @1, @"model": @"whisper-turbo", @"error": @"model_missing",
        @"cancel": @0, @"retry": @21, @"progress": @0});
    [controller buildPage];
    NSCAssert(containsLabel(page, @"Una trascrizione locale non è riuscita") && containsLabel(page, @"model missing"),
              @"A failed local transcription explains itself");
    resumeQueue = (NSButton *)viewWithIdentifier(page, @"localQueueResume");
    NSCAssert(resumeQueue && resumeQueue.enabled, @"A failed local transcription can be resumed here");
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];
    NSString *queuePNG = [directory stringByAppendingPathComponent:@"settings-it-advanced-queue.png"];
    NSCAssert([windowPNG(controller) writeToFile:queuePNG atomically:YES], @"Local queue recovery preview must render");
    [resumeQueue performClick:nil];
    NSCAssert([lastAction() isEqual:@"resume"] && lastJob() == 21,
              @"Resume carries the failed job id to the local queue");
    setQueue(nil);
    [controller buildPage];
    NSCAssert(!containsLabel(page, @"Trascrizione locale"), @"An idle local queue stays out of the way");

    id activity = [controller valueForKey:@"activity"];
    NSView *activityView = [activity view];
    NSCAssert(activityView.superview == page, @"Activity and diagnostics is embedded in the same subpage");
    NSCAssert(NSMaxY(activityView.frame) > NSHeight(page.bounds) - 110 && NSMaxY(activityView.frame) < NSHeight(page.bounds) - 90,
              @"The activity view starts below the breadcrumb band");
    NSDictionary *call = @{@"id": @7, @"label": @"Design review", @"title": @"Design review", @"started_at_ms": @1792146065444, @"state": @"completed",
        @"status": @"needs_attention", @"outcome": @"Recap needs attention", @"reason": @"A generated citation did not match.",
        @"turn_count": @12, @"needs_attention": @YES, @"operations": @[], @"artifacts": @[],
        @"attempts": @[], @"retry_request": @{@"action": @"recap", @"session_id": @7},
        @"retry_reason": @"Review the recorded failure and retry.", @"safe_report": @"Session 7\nNo captured content.",
        @"local_transcription": @{@"can_retranscribe": @NO, @"reason": @"Saved audio is missing.", @"language": @"it", @"versions": @[]}};
    [activity setValue:@{@"summary": @{@"total_calls": @1, @"needs_attention": @1, @"running": @0}, @"calls": @[call]} forKey:@"snapshot"];
    [activity performSelector:@selector(render)];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];
    NSCAssert(containsLabel(activityView, @"Design review") && (containsLabel(activityView, @"Non riuscita") || containsLabel(activityView, @"Failed")),
              @"Activity lists all calls, including the ones that need attention");
    NSCAssert(containsLabel(activityView, @"Riprova") || containsLabel(activityView, @"Retry"), @"Recovery by retrying has its home in Advanced");
    NSCAssert(containsLabel(activityView, @"Copia diagnostica") || containsLabel(activityView, @"Copy diagnostics"), @"Diagnostics recovery has its home in Advanced");
    NSString *activityPNG = [directory stringByAppendingPathComponent:@"settings-it-advanced-activity.png"];
    NSCAssert([windowPNG(controller) writeToFile:activityPNG atomically:YES], @"Italian Activity preview must render");

    /* Settings configure only: no page acts on “the latest session”. */
    for (NSString *category in @[@"General", @"Permissions", @"AI providers", @"Transcription", @"Live translation", @"Advanced"]) {
        [controller setValue:category forKey:@"category"];
        [controller setValue:nil forKey:@"advancedPage"];
        [controller buildPage];
        NSCAssert(!viewMentionsLatestSession([controller valueForKey:@"page"]),
                  @"Settings offers no action on the latest session");
        if ([category isEqual:@"Advanced"]) {
            [controller setValue:@"Cloud transcription" forKey:@"advancedPage"];
            [controller buildPage];
            NSCAssert(!viewMentionsLatestSession([controller valueForKey:@"page"]),
                      @"Cloud transcription configures the next calls, not the latest session");
            NSCAssert(!containsLabel([controller valueForKey:@"page"], @"Anteprima ultimo invio") &&
                      !containsLabel([controller valueForKey:@"page"], @"Trascrivi ultima sessione salvata"),
                      @"The latest-session cloud actions are gone");
        }
    }
    [controller setValue:fixture forKey:@"settings"];
    [controller setValue:nil forKey:@"advancedPage"];
    setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
}

static void verifyTranscriptionSettings(AscoltoSettingsWindow *controller, NSString *directory,
                                       ascolto_local_models_snapshot_t *modelsPtr,
                                       void (^setMenuFixtures)(NSMenu*, NSMenu*, NSMenu*)) {
    NSMenu *(^makeMenu)(NSString*, NSString*) = ^NSMenu*(NSString *title, NSString *itemTitle) {
        NSMenu *m = [[NSMenu alloc] initWithTitle:title];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:itemTitle action:nil keyEquivalent:@""];
        item.state = NSControlStateValueOn; [m addItem:item]; return m;
    };
    if (setMenuFixtures) {
        setMenuFixtures(makeMenu(@"Language", @"Automatica"),
                        makeMenu(@"Speakers", @"Automatico"),
                        makeMenu(@"Microphone", @"Predefinito di sistema"));
    }

    controller.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
    [controller setValue:@"Transcription" forKey:@"category"];
    [controller.window setContentSize:NSMakeSize(1080, 720)];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    NSView *page = [controller valueForKey:@"page"];
    NSCAssert(containsLabel(page, @"Trascrizione") && containsLabel(page, @"Audio"),
              @"Transcription settings page contains Trascrizione and Audio sections");
    NSCAssert(containsLabel(page, @"Modello in uso") && containsLabel(page, @"Lingua delle call") &&
              containsLabel(page, @"Riconoscimento parlanti"),
              @"Transcription card holds model, language and speaker recognition");
    NSCAssert(containsLabel(page, @"Microfono") &&
              containsLabel(page, @"Conserva l’audio dopo la trascrizione"),
              @"Audio card holds microphone and audio retention");
    NSCAssert(!containsLabel(page, @"Audio della call") && !viewWithIdentifier(page, @"sysMenu"),
              @"macOS records call audio from the system tap; there is no call audio device picker");

    NSButton *changeBtn = (NSButton *)viewWithIdentifier(page, @"changeTranscriptionModel");
    NSCAssert(changeBtn != nil && changeBtn.action == NSSelectorFromString(@"openModelSheet:"),
              @"Change button exists and opens the model sheet");

    NSString *transcriptionPNG = [directory stringByAppendingPathComponent:@"settings-it-transcription.png"];
    NSCAssert([windowPNG(controller) writeToFile:transcriptionPNG atomically:YES],
              @"Italian Transcription preview must render");

    /* Setup models for the model sheet preview matching 05_Trascrizione_-_scelta_modello.png:
       - Whistle: selected, included -> "In uso"
       - Whisper: missing -> "Scarica"
       - Parakeet: downloading (412 of 941 MB) -> progress and "Annulla"
       - Qwen3: ready -> "Usa" and "Rimuovi"
       - Nemotron: experimental row collapsed
    */
    snprintf(modelsPtr->selected, sizeof(modelsPtr->selected), "whistle");
    modelsPtr->available_bytes = 32000000000ULL;
    modelsPtr->models[0].selected = YES;
    modelsPtr->models[0].state = ASCOLTO_MODEL_INCLUDED;
    modelsPtr->models[1].selected = NO;
    modelsPtr->models[1].state = ASCOLTO_MODEL_MISSING;
    modelsPtr->models[2].selected = NO;
    modelsPtr->models[2].state = ASCOLTO_MODEL_DOWNLOADING;
    modelsPtr->models[2].transferred = 412000000;
    modelsPtr->models[2].bytes = 941000000;
    modelsPtr->models[3].selected = NO;
    modelsPtr->models[3].state = ASCOLTO_MODEL_READY;
    modelsPtr->models[4].selected = NO;
    modelsPtr->models[4].state = ASCOLTO_MODEL_MISSING;
    modelsPtr->models[5].selected = NO;
    modelsPtr->models[5].state = ASCOLTO_MODEL_MISSING;

    [controller openModelSheet:nil];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    NSWindow *sheet = controller.window.attachedSheet;
    NSCAssert(sheet != nil, @"Model sheet is attached");

    /* Acceptance Criterion 1: All four model states shown */
    NSView *sheetView = sheet.contentView;
    NSCAssert(containsLabel(sheetView, @"Modello di trascrizione"), @"Sheet title matches design");
    NSCAssert(containsLabel(sheetView, @"Gira sul Mac. Si scarica solo se lo chiedi. 32 GB liberi."),
              @"Sheet subtitle matches design");
    NSCAssert(containsLabel(sheetView, @"In uso"), @"State 1: In use is shown");
    NSButton *dlBtn = (NSButton *)viewWithIdentifier(sheetView, @"download:whisper-turbo-q5");
    NSCAssert(dlBtn && [dlBtn.title isEqual:@"Scarica"], @"State 2: Download / missing is shown");
    NSButton *cancelBtn = (NSButton *)viewWithIdentifier(sheetView, @"cancel:parakeet-v3-q8");
    NSCAssert(cancelBtn && [cancelBtn.title isEqual:@"Annulla"] && containsLabel(sheetView, @"412 di 941 MB"),
              @"State 3: Downloading with progress and cancel is shown");
    NSButton *useBtn = (NSButton *)viewWithIdentifier(sheetView, @"use:qwen3-asr-1.7b");
    NSButton *removeBtn = (NSButton *)viewWithIdentifier(sheetView, @"remove:qwen3-asr-1.7b");
    NSCAssert(useBtn && removeBtn && [useBtn.title isEqual:@"Usa"] && [removeBtn.title isEqual:@"Rimuovi"],
              @"State 4: Ready with use and remove is shown");
    /* The bundled engine ships with the app: switching back to it needs no
       download, and it is not removable. */
    modelsPtr->selected[0] = '\0';
    modelsPtr->models[0].selected = NO;
    modelsPtr->models[1].selected = YES;
    [controller performSelector:@selector(renderLocalModels)];
    NSButton *bundledUse = (NSButton *)viewWithIdentifier(sheetView, @"use:whistle");
    NSButton *bundledRemove = (NSButton *)viewWithIdentifier(sheetView, @"remove:whistle");
    NSCAssert(bundledUse && !bundledUse.hidden, @"The bundled engine offers Use when it is not selected");
    NSCAssert(!bundledRemove || bundledRemove.hidden, @"The bundled engine is not offered for removal");

    snprintf(modelsPtr->selected, sizeof(modelsPtr->selected), "%s", modelsPtr->models[1].id);
    modelsPtr->models[1].state = ASCOLTO_MODEL_ERROR;
    [controller performSelector:@selector(renderLocalModels)];
    NSButton *repair = (NSButton *)viewWithIdentifier(sheetView, @"download:whisper-turbo-q5");
    NSCAssert(repair.enabled && !containsLabel(sheetView, @"In uso"), @"A damaged selection offers repair");
    modelsPtr->models[1].state = ASCOLTO_MODEL_UNSUPPORTED;
    snprintf(modelsPtr->models[1].message, sizeof(modelsPtr->models[1].message), "Native runtime is unavailable");
    [controller performSelector:@selector(renderLocalModels)];
    repair = (NSButton *)viewWithIdentifier(sheetView, @"download:whisper-turbo-q5");
    NSCAssert(repair && !repair.enabled && containsLabel(sheetView, @"Native runtime is unavailable"),
              @"An unsupported selection shows why it is unavailable");
    modelsPtr->models[1].message[0] = 0;
    modelsPtr->models[1].state = ASCOLTO_MODEL_MISSING;

    /* Acceptance Criterion 2: Experimental models grouped separately */
    NSCAssert(containsLabel(sheetView, @"Modelli sperimentali (da 36 GB)"),
              @"Experimental models row is displayed separately");
    NSCAssert(!containsLabel(sheetView, @"Nemotron 3.5 Transcribe"),
              @"Nemotron is initially collapsed");
    NSButton *expBtn = (NSButton *)viewWithIdentifier(sheetView, @"experimentalModels");
    NSCAssert(expBtn != nil, @"Experimental models toggle button exists");

    /* Acceptance Criterion 3: Choice applies from next call */
    NSCAssert(containsLabel(sheetView, @"Il modello scelto vale dalla prossima call."),
              @"Note explains model choice applies from next call");

    NSString *modelsPNG = [directory stringByAppendingPathComponent:@"settings-it-transcription-models.png"];
    NSCAssert([windowPNG(controller) writeToFile:modelsPNG atomically:YES],
              @"Italian Transcription models preview must render");

    /* Test toggling experimental models */
    [NSApp sendAction:expBtn.action to:expBtn.target from:expBtn];
    NSCAssert(containsLabel(sheetView, @"Nemotron 3.5 Transcribe"),
              @"Toggling experimental section reveals Nemotron card");
    NSCAssert(viewWithIdentifier(sheetView, @"nemotronPrecision") != nil,
              @"Nemotron precision selector is visible when expanded");
    /* Collapse it back */
    NSButton *chevronBtn = (NSButton *)viewWithIdentifier(sheetView, @"experimentalModels");
    [NSApp sendAction:chevronBtn.action to:chevronBtn.target from:chevronBtn];
    NSCAssert(!containsLabel(sheetView, @"Nemotron 3.5 Transcribe"),
              @"Toggling experimental section again collapses Nemotron card");

    /* Test clicking 'Usa' on Qwen3:
       Updates selected model, updates 'Modello in uso' on the page. */
    [NSApp sendAction:useBtn.action to:useBtn.target from:useBtn];
    NSCAssert(!strcmp(modelsPtr->selected, "qwen3-asr-1.7b"),
              @"Selecting Qwen3 updates the local models selected ID");
    NSTextField *currentSub = [controller valueForKey:@"currentModelSub"];
    NSCAssert([currentSub.stringValue containsString:@"Qwen3-ASR 1.7B"],
              @"Modello in uso on the page immediately reflects the newly chosen model");

    /* Opening on an active 16-bit package seeds the selector only once. */
    [controller closeModelSheet:nil];
    snprintf(modelsPtr->selected, sizeof(modelsPtr->selected), "%s", modelsPtr->models[5].id);
    modelsPtr->models[5].state = ASCOLTO_MODEL_ERROR;
    [controller openModelSheet:nil];
    sheetView = controller.window.attachedSheet.contentView;
    NSSegmentedControl *precision = (NSSegmentedControl *)viewWithIdentifier(sheetView, @"nemotronPrecision");
    NSCAssert(precision && precision.selectedSegment == 1, @"Open on the selected precision");
    NSCAssert([(NSButton *)viewWithIdentifier(sheetView, @"download:nemotron-3.5-bf16-ssd") isEnabled],
              @"Repair a damaged selected experimental package");
    precision.selectedSegment = 0;
    [NSApp sendAction:precision.action to:precision.target from:precision];
    [controller performSelector:@selector(renderLocalModels)];
    precision = (NSSegmentedControl *)viewWithIdentifier(sheetView, @"nemotronPrecision");
    NSCAssert(precision.selectedSegment == 0, @"Refresh keeps the displayed precision");
    chevronBtn = (NSButton *)viewWithIdentifier(sheetView, @"experimentalModels");
    [NSApp sendAction:chevronBtn.action to:chevronBtn.target from:chevronBtn];
    NSCAssert(!viewWithIdentifier(sheetView, @"nemotronPrecision"), @"An active package can be collapsed");
    modelsPtr->models[5].state = ASCOLTO_MODEL_MISSING;

    /* Close the sheet */
    NSButton *doneBtn = (NSButton *)viewWithIdentifier(sheetView, @"doneModelSheet");
    NSCAssert(doneBtn != nil, @"Done button exists");
    [NSApp sendAction:doneBtn.action to:doneBtn.target from:doneBtn];
    NSCAssert(controller.window.attachedSheet == nil, @"Sheet is closed after clicking Fine");

    /* Restore selected model to whistle */
    snprintf(modelsPtr->selected, sizeof(modelsPtr->selected), "whistle");
    modelsPtr->models[0].selected = YES;
    modelsPtr->models[3].selected = NO;
    if (setMenuFixtures) setMenuFixtures(nil, nil, nil);
    setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
}

static void verifySettingsShell(AscoltoSettingsWindow *controller, NSString *directory,
                                void (^setPermissions)(NSInteger, NSInteger, NSInteger, NSInteger)) {
    NSArray *navigation = [controller valueForKey:@"navigationButtons"];
    NSArray *identifiers = [navigation valueForKey:@"identifier"];
    NSUInteger general = [identifiers indexOfObject:@"General"];
    NSUInteger permissions = [identifiers indexOfObject:@"Permissions"];
    NSCAssert(general != NSNotFound && permissions == general + 1,
              @"Permissions is a settings page indented below Settings, right after General");
    NSStackView *pageNavigation = [controller valueForKey:@"pageNavigation"];
    NSView *sidebar = [controller valueForKey:@"sidebar"];
    NSView *page = [controller valueForKey:@"page"];
    NSTextField *subtitle = nil;
    for (NSView *view in sidebar.subviews)
        if ([view isKindOfClass:NSTextField.class] && [[(NSTextField *)view stringValue] isEqual:@"on this Mac"])
            subtitle = (NSTextField *)view;

    /* Italian previews of the two real pages built in this ticket. */
    controller.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
    AscoltoSetUILanguagePreference(@"system");
    [controller setValue:@"General" forKey:@"category"];
    [controller buildPage];
    [controller.window makeKeyAndOrderFront:nil];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];
    NSCAssert(!pageNavigation.hidden, @"Settings opens with its pages indented under Settings");
    NSCAssert(!viewHasBackLink(page), @"Settings pages have no back link");
    NSCAssert([subtitle.stringValue isEqual:@"sul Mac"], @"The sidebar stays identical in Settings");
    NSString *generalPNG = [directory stringByAppendingPathComponent:@"settings-it-general.png"];
    NSCAssert([windowPNG(controller) writeToFile:generalPNG atomically:YES], @"Italian General preview must render");
    NSCAssert(containsLabel(page, @"Lingua dell’interfaccia") && containsLabel(page, @"Cartella delle call") &&
              containsLabel(page, @"Monitoraggio automatico") && containsLabel(page, @"Introduzione"),
              @"General holds language, call folder, monitoring and introduction");
    NSPopUpButton *language = (NSPopUpButton *)viewWithIdentifier(page, @"interfaceLanguage");
    NSCAssert(language.numberOfItems == 3 && [language.titleOfSelectedItem isEqual:@"Come il sistema"],
              @"General offers system, Italian and English, defaulting to the system language");
    NSSwitch *monitoring = (NSSwitch *)viewWithIdentifier(page, @"automaticMonitoring");
    NSCAssert(monitoring.state == NSControlStateValueOn, @"General reflects the saved automatic monitoring preference");
    NSCAssert(!viewHasLegacyControls(page), @"General has no legacy controls");

    /* Choosing a language persists it and rebuilds the sidebar copy. */
    unsetenv("ASCOLTO_UI_LANGUAGE");
    NSMenuItem *italian = nil;
    for (NSMenuItem *item in language.itemArray) if ([item.representedObject isEqual:@"it"]) italian = item;
    NSCAssert(italian != nil, @"General exposes an Italian choice");
    [language selectItem:italian];
    [NSApp sendAction:language.action to:language.target from:language];
    NSCAssert([AscoltoUILanguagePreference() isEqual:@"it"], @"The interface language choice is persisted");
    NSPopUpButton *chosen = (NSPopUpButton *)viewWithIdentifier(page, @"interfaceLanguage");
    NSCAssert([chosen.titleOfSelectedItem isEqual:@"Italiano"], @"The saved language is shown after rebuilding the page");
    NSMenuItem *system = nil;
    for (NSMenuItem *item in chosen.itemArray) if ([item.representedObject isEqual:@"system"]) system = item;
    [chosen selectItem:system];
    [NSApp sendAction:chosen.action to:chosen.target from:chosen];
    NSCAssert(AscoltoFollowsSystemLanguage() && [AscoltoUILanguagePreference() isEqual:@"system"], @"Following the system language stays a saved choice");
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);

    setPermissions(ASCOLTO_PERMISSION_GRANTED, ASCOLTO_PERMISSION_NOT_DETERMINED,
                   ASCOLTO_PERMISSION_NOT_DETERMINED, ASCOLTO_PERMISSION_NOT_DETERMINED);
    [controller setValue:@"Permissions" forKey:@"category"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];
    NSCAssert(!pageNavigation.hidden, @"Permissions stays indented under Settings");
    NSCAssert(!viewHasBackLink(page), @"Permissions has no back link");
    NSCAssert(containsLabel(page, @"Permessi") && containsLabel(page, @"Necessario") && containsLabel(page, @"Facoltativo"),
              @"Permissions lists necessary and optional grants");
    NSCAssert(!containsLabel(page, @"Completa la configurazione"), @"Permissions has no summary banner");
    NSString *permissionsPNG = [directory stringByAppendingPathComponent:@"settings-it-permissions.png"];
    NSCAssert([windowPNG(controller) writeToFile:permissionsPNG atomically:YES], @"Italian Permissions preview must render");

    /* Status is carried by shape and text, not colour alone. */
    NSTextField *micStatus = (NSTextField *)viewWithIdentifier(page, @"permissionStatus:microphonePermission");
    NSTextField *audioStatus = (NSTextField *)viewWithIdentifier(page, @"permissionStatus:audioCapturePermission");
    NSTextField *axStatus = (NSTextField *)viewWithIdentifier(page, @"permissionStatus:accessibilityPermission");
    NSTextField *calendarStatus = (NSTextField *)viewWithIdentifier(page, @"permissionStatus:calendarPermission");
    NSImageView *micIcon = (NSImageView *)viewWithIdentifier(page, @"permissionStatusIcon:microphonePermission");
    NSImageView *audioIcon = (NSImageView *)viewWithIdentifier(page, @"permissionStatusIcon:audioCapturePermission");
    NSImageView *axIcon = (NSImageView *)viewWithIdentifier(page, @"permissionStatusIcon:accessibilityPermission");
    NSCAssert([micStatus.stringValue isEqual:@"Concesso"] && micIcon.image, @"Granted microphone reads as granted");
    NSCAssert([audioStatus.stringValue isEqual:@"Manca"] && audioIcon.image, @"Missing system audio reads as missing");
    NSCAssert([axStatus.stringValue isEqual:@"Non attivo"] && axIcon.image, @"An optional grant reads as not active");
    NSCAssert([calendarStatus.stringValue isEqual:@"Non attivo"], @"Calendar reads as not active");
    NSCAssert(![micIcon.image isEqual:audioIcon.image] && ![audioIcon.image isEqual:axIcon.image],
              @"Each status has a distinct icon shape");
    NSCAssert([micIcon.accessibilityLabel isEqual:@"Concesso"], @"The status icon repeats its text for VoiceOver");
    NSCAssert([micStatus.stringValue isEqual:@"Concesso"] && badgePermissionCount(controller) == 1,
              @"One required permission missing matches the badge");
    NSCAssert(missingRequiredPermissions(controller) == badgePermissionCount(controller),
              @"Required-permission count matches the badge");

    AscoltoButton *micButton = (AscoltoButton *)viewWithIdentifier(page, @"permissionAction:microphonePermission");
    AscoltoButton *audioButton = (AscoltoButton *)viewWithIdentifier(page, @"permissionAction:audioCapturePermission");
    AscoltoButton *axButton = (AscoltoButton *)viewWithIdentifier(page, @"permissionAction:accessibilityPermission");
    NSCAssert(micButton.hidden, @"A granted permission has no action");
    NSCAssert(!audioButton.hidden && [audioButton.title isEqual:@"Consenti"] && audioButton.enabled,
              @"A missing required permission offers consent");
    NSCAssert(!axButton.hidden && [axButton.title isEqual:@"Consenti"] && axButton.style == AscoltoButtonStylePlain,
              @"An optional permission offers a quiet action");
    NSCAssert(audioButton.style == AscoltoButtonStylePrimary, @"The missing required action is the primary one");
    NSCAssert(audioButton.action == NSSelectorFromString(@"onRequestSysAudioPermission:") &&
              micButton.action == NSSelectorFromString(@"onMicrophonePrivacy:") &&
              axButton.action == NSSelectorFromString(@"onRequestAccessibility:"),
              @"Permission rows keep their native request actions");

    /* The count follows live state, and the badge follows it too. */
    setPermissions(ASCOLTO_PERMISSION_GRANTED, ASCOLTO_PERMISSION_GRANTED,
                   ASCOLTO_PERMISSION_GRANTED, ASCOLTO_PERMISSION_GRANTED);
    [controller buildPage];
    NSCAssert(badgePermissionCount(controller) == 0 && missingRequiredPermissions(controller) == 0,
              @"With every grant allowed the badge disappears");
    for (NSString *key in @[@"microphonePermission", @"audioCapturePermission", @"accessibilityPermission", @"calendarPermission"])
        NSCAssert([((NSTextField *)viewWithIdentifier(page, [@"permissionStatus:" stringByAppendingString:key])).stringValue isEqual:@"Concesso"],
                  @"Every granted permission reads as granted");

    setPermissions(ASCOLTO_PERMISSION_NOT_DETERMINED, ASCOLTO_PERMISSION_DENIED,
                   ASCOLTO_PERMISSION_NOT_DETERMINED, ASCOLTO_PERMISSION_DENIED);
    [controller buildPage];
    NSCAssert(badgePermissionCount(controller) == 2 && missingRequiredPermissions(controller) == 2,
              @"Both missing required permissions are counted");
    NSTextField *micMissing = (NSTextField *)viewWithIdentifier(page, @"permissionStatus:microphonePermission");
    NSTextField *audioDenied = (NSTextField *)viewWithIdentifier(page, @"permissionStatus:audioCapturePermission");
    NSCAssert([micMissing.stringValue isEqual:@"Manca"] && [audioDenied.stringValue isEqual:@"Manca"],
              @"Undetermined and denied required grants are both shown as missing");

    /* While a system audio request runs, the row shows progress, not a dead button. */
    gAudioPermissionChecking = YES;
    [controller refreshNativeValues];
    AscoltoButton *audioChecking = (AscoltoButton *)viewWithIdentifier(page, @"permissionAction:audioCapturePermission");
    NSProgressIndicator *audioSpinner = (NSProgressIndicator *)viewWithIdentifier(page, @"permissionSpinner:audioCapturePermission");
    NSCAssert([audioDenied.stringValue isEqual:@"Verifica in corso…"] && !audioChecking.enabled &&
              audioSpinner && !audioSpinner.hidden && micMissing.stringValue.length && [micMissing.stringValue isEqual:@"Manca"],
              @"A pending system audio request shows a spinner and disables only its own button");
    gAudioPermissionChecking = NO;
    [controller refreshNativeValues];
    NSCAssert([audioDenied.stringValue isEqual:@"Manca"] && audioChecking.enabled && audioSpinner.hidden,
              @"The finished request restores the normal row");

    /* The badge moves from Settings to Permissions while Settings is open. */
    NSView *badge = [controller valueForKey:@"settingsBadge"];
    [sidebar layoutSubtreeIfNeeded];
    NSRect settingsRect = [(NSButton *)navigation[1] convertRect:((NSButton *)navigation[1]).bounds toView:sidebar];
    NSButton *permissionsButton = nil;
    for (NSButton *button in navigation) if ([button.identifier isEqual:@"Permissions"]) permissionsButton = button;
    NSRect permissionsRect = [permissionsButton convertRect:permissionsButton.bounds toView:sidebar];
    NSRect badgeRect = [badge convertRect:badge.bounds toView:sidebar];
    NSCAssert(permissionsButton && fabs(NSMidY(badgeRect) - NSMidY(permissionsRect)) < 2,
              @"In Settings the permission badge sits on the Permissions row");
    [controller setValue:@"Call" forKey:@"category"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [sidebar layoutSubtreeIfNeeded];
    badgeRect = [badge convertRect:badge.bounds toView:sidebar];
    NSCAssert(fabs(NSMidY(badgeRect) - NSMidY(settingsRect)) < 4,
              @"On Call the permission badge sits on the Settings row");
    NSButton *importButton = (NSButton *)viewWithIdentifier([controller valueForKey:@"page"], @"importFolder");
    NSCAssert(importButton && importButton.action == NSSelectorFromString(@"importFolderPressed:"),
              @"Call list header exposes Import folder action");
    NSCAssert([importButton.title isEqual:@"Importa cartella…"],
              @"Call list Import folder button uses localized copy");

    /* Verify absence of Recording page and routing fallback */
    NSArray *pageButtons = [controller valueForKey:@"pageButtons"];
    for (NSButton *btn in pageButtons) {
        NSCAssert(![btn.identifier isEqual:@"Recording"], @"Recording page must not exist in sidebar");
    }
    [controller showSection:@"Recording"];
    NSCAssert([[controller valueForKey:@"category"] isEqual:@"Transcription"],
              @"Requested section 'Recording' must fall back to 'Transcription'");
    [controller cancelWorker];
    [controller setValue:@NO forKey:@"busy"];

    /* No settings page still exposes the legacy cloud flow. */
    setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
    for (NSString *category in @[@"General", @"Permissions", @"AI providers", @"Transcription", @"Live translation", @"Advanced"]) {
        [controller setValue:category forKey:@"category"];
        [controller buildPage];
        NSCAssert(!viewHasLegacyControls([controller valueForKey:@"page"]),
                  @"Settings keeps no legacy cloud controls");
    }
    AscoltoSetUILanguagePreference(@"system");
    [NSUserDefaults.standardUserDefaults setObject:@"system" forKey:@"uiLanguage"];
    setPermissions(ASCOLTO_PERMISSION_GRANTED, ASCOLTO_PERMISSION_NOT_DETERMINED,
                   ASCOLTO_PERMISSION_GRANTED, ASCOLTO_PERMISSION_DENIED);
    [controller setValue:@"General" forKey:@"category"];
    [controller buildPage];
}

static void verifyTranslationSettings(AscoltoSettingsWindow *controller, NSString *directory) {
    const char *prevLang = getenv("ASCOLTO_UI_LANGUAGE");
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
    [controller setValue:@"Live translation" forKey:@"category"];

    /* Save previous stored preferences for clean restoration */
    id prevTextSize = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelTextSize"];
    id prevHideOnShare = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelHideOnShare"];
    id prevStayOpen = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelStayOpen"];

    /* 1. Defaults with no stored preference */
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelTextSize"];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelHideOnShare"];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelStayOpen"];

    NSCAssert(AscoltoLivePanelTextSizeIndex() == 1, @"Default text size must be Medio (1)");
    NSCAssert(AscoltoLivePanelHideOnShare() == YES, @"Default hide on share must be ON (YES)");
    NSCAssert(AscoltoLivePanelStayOpen() == NO, @"Default stay open must be OFF (NO)");

    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    NSView *page = [controller valueForKey:@"page"];
    NSCAssert(containsLabel(page, @"Traduzione live"), @"Page title is Traduzione live");
    NSCAssert(containsLabel(page, @"Traduzione") &&
              containsLabel(page, @"Traduci in italiano durante la call") &&
              containsLabel(page, @"Sul Mac: nessun testo va al cloud"),
              @"Translation group contains title, row and subtitle");
    NSCAssert(containsLabel(page, @"Pannello live") &&
              containsLabel(page, @"Dimensione del testo") &&
              containsLabel(page, @"Piccolo") && containsLabel(page, @"Medio") && containsLabel(page, @"Grande") &&
              containsLabel(page, @"Tieni il pannello fuori dalle catture dello schermo") &&
              containsLabel(page, @"Alcuni strumenti di cattura ignorano questo flag di finestra. Chiudi il pannello prima di condividere qualcosa di riservato.") &&
              containsLabel(page, @"Resta aperto dopo lo stop") &&
              containsLabel(page, @"Scorciatoia") && containsLabel(page, @"⌥⌘L"),
              @"Live panel group holds size, sharing, stay open, and shortcut");

    /* Controls reflect the un-stored defaults */
    NSSegmentedControl *size = (NSSegmentedControl *)viewWithIdentifier(page, @"livePanelTextSize");
    NSCAssert(size != nil && size.selectedSegment == 1, @"Medio is selected by default with no stored preference");
    NSSwitch *hideSwitch = (NSSwitch *)viewWithIdentifier(page, @"livePanelHideOnShare");
    NSCAssert(hideSwitch != nil && hideSwitch.state == NSControlStateValueOn, @"Hide on share starts ON by default with no stored preference");
    NSSwitch *stayOpenSwitch = (NSSwitch *)viewWithIdentifier(page, @"livePanelStayOpen");
    NSCAssert(stayOpenSwitch != nil && stayOpenSwitch.state == NSControlStateValueOff, @"Stay open starts OFF by default with no stored preference");

    /* 2. Live application of each option & notification posting */
    __block NSInteger notificationCount = 0;
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName:AscoltoLivePanelSettingsDidChangeNotification
                                                                   object:nil
                                                                    queue:nil
                                                               usingBlock:^(NSNotification *note) {
        (void)note;
        notificationCount++;
    }];

    /* Text size change */
    size.selectedSegment = 2; // Grande
    [NSApp sendAction:size.action to:size.target from:size];
    NSCAssert([NSUserDefaults.standardUserDefaults integerForKey:@"livePanelTextSize"] == 2,
              @"Text size selection persists to NSUserDefaults");
    NSCAssert(AscoltoLivePanelTextSizeIndex() == 2, @"Shared accessor reads updated text size");
    NSCAssert(notificationCount == 1, @"Changing text size posts AscoltoLivePanelSettingsDidChangeNotification");

    [controller buildPage];
    size = (NSSegmentedControl *)viewWithIdentifier([controller valueForKey:@"page"], @"livePanelTextSize");
    NSCAssert(size && size.selectedSegment == 2, @"Text size selection is preserved on rebuild");
    // Restore to Medio (1)
    size.selectedSegment = 1;
    [NSApp sendAction:size.action to:size.target from:size];
    NSCAssert(AscoltoLivePanelTextSizeIndex() == 1, @"Shared accessor reads restored text size");
    NSCAssert(notificationCount == 2, @"Restoring text size posts notification");

    /* Hide on share change */
    hideSwitch = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"livePanelHideOnShare");
    hideSwitch.state = NSControlStateValueOff;
    [NSApp sendAction:hideSwitch.action to:hideSwitch.target from:hideSwitch];
    NSCAssert([NSUserDefaults.standardUserDefaults boolForKey:@"livePanelHideOnShare"] == NO,
              @"Hide on share persists to NSUserDefaults");
    NSCAssert(AscoltoLivePanelHideOnShare() == NO, @"Shared accessor reads updated hide on share");
    NSCAssert(notificationCount == 3, @"Toggling hide on share posts notification");

    [controller buildPage];
    hideSwitch = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"livePanelHideOnShare");
    NSCAssert(hideSwitch && hideSwitch.state == NSControlStateValueOff, @"Hide on share is preserved on rebuild");
    // Restore to ON for screenshot
    hideSwitch.state = NSControlStateValueOn;
    [NSApp sendAction:hideSwitch.action to:hideSwitch.target from:hideSwitch];
    NSCAssert(AscoltoLivePanelHideOnShare() == YES, @"Shared accessor reads restored hide on share");
    NSCAssert(notificationCount == 4, @"Restoring hide on share posts notification");

    /* Stay open change */
    stayOpenSwitch = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"livePanelStayOpen");
    stayOpenSwitch.state = NSControlStateValueOn;
    [NSApp sendAction:stayOpenSwitch.action to:stayOpenSwitch.target from:stayOpenSwitch];
    NSCAssert([NSUserDefaults.standardUserDefaults boolForKey:@"livePanelStayOpen"] == YES,
              @"Stay open persists to NSUserDefaults");
    NSCAssert(AscoltoLivePanelStayOpen() == YES, @"Shared accessor reads updated stay open");
    NSCAssert(notificationCount == 5, @"Toggling stay open posts notification");

    [controller buildPage];
    stayOpenSwitch = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"livePanelStayOpen");
    NSCAssert(stayOpenSwitch && stayOpenSwitch.state == NSControlStateValueOn, @"Stay open is preserved on rebuild");
    // Restore to OFF for screenshot
    stayOpenSwitch.state = NSControlStateValueOff;
    [NSApp sendAction:stayOpenSwitch.action to:stayOpenSwitch.target from:stayOpenSwitch];
    NSCAssert(AscoltoLivePanelStayOpen() == NO, @"Shared accessor reads restored stay open");
    NSCAssert(notificationCount == 6, @"Restoring stay open posts notification");

    [[NSNotificationCenter defaultCenter] removeObserver:observer];

    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    NSString *pngPath = [directory stringByAppendingPathComponent:@"settings-it-live-translation.png"];
    NSCAssert([windowPNG(controller) writeToFile:pngPath atomically:YES],
              @"Italian Live translation preview must render");

    /* Restore original defaults */
    if (prevTextSize) [NSUserDefaults.standardUserDefaults setObject:prevTextSize forKey:@"livePanelTextSize"];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelTextSize"];
    if (prevHideOnShare) [NSUserDefaults.standardUserDefaults setObject:prevHideOnShare forKey:@"livePanelHideOnShare"];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelHideOnShare"];
    if (prevStayOpen) [NSUserDefaults.standardUserDefaults setObject:prevStayOpen forKey:@"livePanelStayOpen"];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"livePanelStayOpen"];

    if (prevLang) setenv("ASCOLTO_UI_LANGUAGE", prevLang, 1);
    else unsetenv("ASCOLTO_UI_LANGUAGE");
}

static void verifySummariesSettings(AscoltoSettingsWindow *controller, NSString *directory) {
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
    [controller setValue:@"AI summaries" forKey:@"category"];
    [controller setValue:@"openrouter" forKey:@"provider"];

    NSDictionary *profile = @{
        @"connected": @YES,
        @"model": @"openrouter/auto",
        @"models": @[@{@"id": @"openrouter/auto", @"name": @"openrouter/auto"}],
        @"transcription_models": @[@{@"id": @"fixture-stt", @"name": @"Dedicated STT model from OpenRouter"}]
    };
    NSDictionary *connectedFixture = @{
        @"automatic_recaps": @YES,
        @"selected_provider": @"openrouter",
        @"language": @"Italian",
        @"runtime_ready": @YES,
        @"profiles": @{@"openrouter": profile}
    };
    [controller setValue:connectedFixture forKey:@"settings"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    NSView *page = [controller valueForKey:@"page"];
    NSCAssert(containsLabel(page, @"Riassunti AI"), @"Page title is Riassunti AI");
    NSCAssert(containsLabel(page, @"Provider") &&
              containsLabel(page, @"Servizio") && containsLabel(page, @"OpenRouter") &&
              containsLabel(page, @"Collegamento") && containsLabel(page, @"Collegato"),
              @"Provider group holds service and connected status");
    NSCAssert(containsLabel(page, @"Riassunto") &&
              containsLabel(page, @"Modello") && containsLabel(page, @"openrouter/auto") &&
              containsLabel(page, @"Lingua del riassunto") && containsLabel(page, @"Italiano") &&
              containsLabel(page, @"Riassumi automaticamente") && containsLabel(page, @"Alla fine di ogni call") &&
              containsLabel(page, @"Viene inviato solo il testo trascritto. L’audio resta sul Mac."),
              @"Summary group holds model, language, automatic switch and quiet note");

    /* The switch is bound to this page: browsing another provider and pressing
       it must not enable a route the user is not looking at. */
    NSCAssert(containsLabel(page, @"I riassunti automatici usano openrouter / openrouter/auto"),
              @"The page names the route automatic summaries use");
    NSDictionary *bound = [controller automaticSummariesRequestForEnabled:YES];
    NSCAssert([bound[@"provider"] isEqual:@"openrouter"] &&
              [bound[@"model"] isEqual:@"openrouter/auto"] &&
              [bound[@"automatic_recaps"] boolValue] &&
              [bound[@"action"] isEqual:@"preferences"],
              @"Enabling automatic summaries submits the displayed provider and model");
    NSDictionary *off = [controller automaticSummariesRequestForEnabled:NO];
    NSCAssert([off[@"automatic_recaps"] boolValue] == NO, @"Switching it off keeps the same bound pair");

    NSDictionary *zenProfile = @{
        @"connected": @YES,
        @"model": @"zen/one",
        @"models": @[@{@"id": @"zen/one", @"name": @"Zen One"}]
    };
    NSDictionary *zenFixture = @{
        @"automatic_recaps": @YES,
        @"selected_provider": @"openrouter",
        @"automatic_route": @{@"provider": @"openrouter", @"model": @"openrouter/auto"},
        @"language": @"Italian",
        @"runtime_ready": @YES,
        @"profiles": @{@"openrouter": profile, @"opencode-zen": zenProfile}
    };
    [controller setValue:zenFixture forKey:@"settings"];
    [controller setValue:@"opencode-zen" forKey:@"provider"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    NSView *zenPage = [controller valueForKey:@"page"];
    NSCAssert(containsLabel(zenPage, @"I riassunti automatici usano openrouter / openrouter/auto"),
              @"A browsed but inactive provider is never claimed as the enabled route");
    NSDictionary *zenBound = [controller automaticSummariesRequestForEnabled:YES];
    NSCAssert([zenBound[@"provider"] isEqual:@"opencode-zen"] && [zenBound[@"model"] isEqual:@"zen/one"],
              @"The OpenCode page binds its own provider and model");
    [controller setValue:@"openrouter" forKey:@"provider"];
    [controller setValue:connectedFixture forKey:@"settings"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    page = [controller valueForKey:@"page"];

    /* OpenAI keeps the account sign-in and the shared page: service picker,
       model and Disconnect are still reachable there. */
    {
        NSDictionary *openaiProfile = @{@"connected": @YES, @"model": @"gpt-5",
            @"models": @[@{@"id": @"gpt-5", @"name": @"gpt-5"}]};
        NSDictionary *openaiFixture = @{@"automatic_recaps": @NO, @"selected_provider": @"openai",
            @"automatic_route": @{@"provider": @"openai", @"model": @"gpt-5"},
            @"language": @"Italian", @"runtime_ready": @YES,
            @"profiles": @{@"openai": openaiProfile}, @"accounts": @[]};
        [controller setValue:openaiFixture forKey:@"settings"];
        [controller setValue:@"openai" forKey:@"provider"];
        [controller buildPage];
        [controller.window.contentView layoutSubtreeIfNeeded];
        NSView *openaiPage = [controller valueForKey:@"page"];
        NSCAssert(viewWithIdentifier(openaiPage, @"servicePopup") != nil,
                  @"The OpenAI page still offers the service picker");
        NSCAssert(viewWithIdentifier(openaiPage, @"summaryModelPopup") != nil,
                  @"The OpenAI page still offers the model picker");
        NSButton *openaiConnect = [controller valueForKey:@"connect"];
        NSCAssert(openaiConnect && [openaiConnect.title isEqual:@"Continue with ChatGPT"] && openaiConnect.image,
                  @"The OpenAI page keeps its sign-in button");
        NSPopUpButton *services = (NSPopUpButton *)viewWithIdentifier(openaiPage, @"servicePopup");
        BOOL go = NO, zen = NO;
        for (NSMenuItem *item in services.itemArray) {
            if ([item.representedObject isEqual:@"opencode-go"]) go = YES;
            if ([item.representedObject isEqual:@"opencode-zen"]) zen = YES;
        }
        NSCAssert(go && zen, @"Go and Zen are separate connections in the picker");
    }
    [controller setValue:@"openrouter" forKey:@"provider"];
    [controller setValue:connectedFixture forKey:@"settings"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];

    NSString *connectedPNG = [directory stringByAppendingPathComponent:@"settings-it-ai-summaries-connected.png"];
    NSCAssert([windowPNG(controller) writeToFile:connectedPNG atomically:YES],
              @"AI summaries connected preview must render");

    /* Acceptance Criterion 2: Disconnect confirms and keeps existing transcripts and summaries */
    NSButton *discBtn = (NSButton *)viewWithIdentifier(page, @"disconnectProvider");
    NSCAssert(discBtn != nil, @"Disconnect button exists in connected state");
    [NSApp sendAction:discBtn.action to:discBtn.target from:discBtn];

    NSWindow *sheet = controller.window.attachedSheet;
    NSCAssert(sheet != nil, @"Disconnect confirmation sheet is attached");
    NSView *sheetView = sheet.contentView;
    NSCAssert(containsLabel(sheetView, @"Disconnettere OpenRouter?"), @"Sheet title asks confirmation with provider name");
    NSCAssert(containsLabel(sheetView, @"La chiave viene rimossa e i riassunti automatici si spengono.") &&
              containsLabel(sheetView, @"Trascrizioni e riassunti già creati restano."),
              @"Sheet explains key removal and confirms transcripts/summaries are kept");

    NSString *confirmPNG = [directory stringByAppendingPathComponent:@"settings-it-ai-summaries-disconnect-confirm.png"];
    NSCAssert([windowPNG(controller) writeToFile:confirmPNG atomically:YES],
              @"Disconnect confirmation preview must render");

    /* Test Cancel (Annulla): closes sheet and keeps provider connected */
    NSButton *cancelBtn = (NSButton *)viewWithIdentifier(sheetView, @"cancelDisconnect");
    NSCAssert(cancelBtn != nil, @"Cancel button exists on disconnect sheet");
    [NSApp sendAction:cancelBtn.action to:cancelBtn.target from:cancelBtn];
    NSCAssert(controller.window.attachedSheet == nil, @"Cancel dismisses the confirmation sheet");
    NSCAssert([profile[@"connected"] boolValue], @"Provider remains connected after cancel");

    /* Test Confirm (Disconnetti): closes sheet and requests disconnect */
    [NSApp sendAction:discBtn.action to:discBtn.target from:discBtn];
    sheet = controller.window.attachedSheet;
    NSCAssert(sheet != nil, @"Sheet reopens on Disconnect click");
    sheetView = sheet.contentView;
    NSButton *confirmBtn = (NSButton *)viewWithIdentifier(sheetView, @"confirmDisconnect");
    NSCAssert(confirmBtn != nil, @"Confirm disconnect button exists");
    [NSApp sendAction:confirmBtn.action to:confirmBtn.target from:confirmBtn];
    NSCAssert(controller.window.attachedSheet == nil, @"Confirm dismisses the sheet");

    /* Disconnected state */
    [controller setValue:@NO forKey:@"busy"];
    NSDictionary *disconnectedProfile = @{@"connected": @NO};
    NSDictionary *disconnectedFixture = @{
        @"automatic_recaps": @NO,
        @"selected_provider": @"openrouter",
        @"language": @"Italian",
        @"runtime_ready": @YES,
        @"profiles": @{@"openrouter": disconnectedProfile}
    };
    [controller setValue:disconnectedFixture forKey:@"settings"];
    [controller buildPage];
    [controller.window.contentView layoutSubtreeIfNeeded];
    [controller.window displayIfNeeded];

    page = [controller valueForKey:@"page"];
    NSCAssert(containsLabel(page, @"Non collegato"), @"Disconnected state shows Non collegato");
    NSCAssert(containsLabel(page, @"API key") && containsLabel(page, @"Salvata nel Portachiavi"),
              @"Disconnected state shows API key label and Keychain subtitle");
    NSCAssert(containsLabel(page, @"Ottieni una API key ↗") && containsLabel(page, @"Verifica e collega"),
              @"Disconnected state holds get key link and verify button");
    NSCAssert(containsLabel(page, @"I riassunti sono facoltativi: senza provider le call vengono comunque trascritte.") &&
              containsLabel(page, @"Viene inviato solo il testo trascritto. L’audio resta sul Mac."),
              @"Disconnected state shows full quiet notes");

    NSString *discPNG = [directory stringByAppendingPathComponent:@"settings-it-ai-summaries-disconnected.png"];
    NSCAssert([windowPNG(controller) writeToFile:discPNG atomically:YES],
              @"AI summaries disconnected preview must render");
    setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
}

/* The correction row follows the Whisper turbo package: disabled with a
 * Download action while it is missing, enabled with the saved value once
 * READY. Downloading it never changes the post-call engine selection. */
static void verifyLiveCorrectionSettings(AscoltoSettingsWindow *controller, NSString *directory,
                                         ascolto_local_models_snapshot_t *modelsPtr,
                                         NSString* (^lastModelAction)(void)) {
    const char *previousLanguage = getenv("ASCOLTO_UI_LANGUAGE");
    char savedLanguage[8] = "en";
    if (previousLanguage && (*previousLanguage == 'i' || *previousLanguage == 'e'))
        snprintf(savedLanguage, sizeof(savedLanguage), "%s", *previousLanguage == 'i' ? "it" : "en");
    char savedSelected[40];
    snprintf(savedSelected, sizeof(savedSelected), "%s", modelsPtr->selected);
    setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
    [controller setValue:@"Transcription" forKey:@"category"];

    modelsPtr->models[1].state = ASCOLTO_MODEL_MISSING;
    modelsPtr->models[1].transferred = 0;
    modelsPtr->revision++;
    controller.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    __block NSView *blockMissingPage = nil;
    __block NSSwitch *blockMissingToggle = nil;
    __block NSButton *blockMissingDownload = nil;
    [controller.window.appearance performAsCurrentDrawingAppearance:^{
        [controller buildPage];
        [controller.window.contentView layoutSubtreeIfNeeded];
        [controller.window displayIfNeeded];
        NSView *page = [controller valueForKey:@"page"];
        NSSwitch *images = (NSSwitch *)viewWithIdentifier(page, @"imageClipboard");
        NSCAssert(images && images.state == NSControlStateValueOff && [images.accessibilityHelp isEqual:@"Attiva per questa call"],
                  @"Clipboard capture stays on for this call when the next call preference is off");
        NSCAssert(containsLabel(page, @"Immagini · dalla prossima chiamata") && containsLabel(page, @"Attiva per questa call"),
                  @"The page shows the current call and next call settings");
        NSCAssert(containsLabel(page, @"Correggi il testo live"), @"The correction row exists");
        NSCAssert(containsLabel(page, @"Richiede Whisper turbo (574 MB)"), @"Missing turbo explains the requirement");
        NSSwitch *rowToggle = (NSSwitch *)viewWithIdentifier(page, @"liveCorrectionToggle");
        NSButton *rowDownload = (NSButton *)viewWithIdentifier(page, @"liveCorrectionDownload");
        NSCAssert(rowToggle && !rowToggle.enabled && rowToggle.state == NSControlStateValueOff,
                  @"The switch is disabled and off while turbo is missing");
        NSCAssert(rowDownload && !rowDownload.hidden && [rowDownload.title isEqual:@"Scarica"],
                  @"A Download action is offered while turbo is missing");
        NSCAssert([windowPNG(controller) writeToFile:
            [directory stringByAppendingPathComponent:@"settings-light-transcription-live-correction-missing.png"]
            atomically:YES], @"Missing turbo preview must render");
        blockMissingPage = page;
        blockMissingToggle = rowToggle;
        blockMissingDownload = rowDownload;
    }];
    (void)blockMissingPage;

    [NSApp sendAction:blockMissingDownload.action to:blockMissingDownload.target from:blockMissingDownload];
    NSCAssert([lastModelAction() isEqual:@"download:whisper-turbo-q5"],
              @"Download starts the Whisper turbo package through the model action");
    NSCAssert(!strcmp(modelsPtr->selected, savedSelected),
              @"Downloading turbo does not change the post-call model selection");
    NSCAssert(blockMissingToggle.enabled && blockMissingToggle.state == NSControlStateValueOn,
              @"The switch becomes enabled and keeps the saved on value once turbo is ready");
    NSView *readyPage = [controller valueForKey:@"page"];
    NSCAssert(containsLabel(readyPage, @"Corregge la trascrizione live pochi secondi dopo con Whisper turbo."),
              @"Ready turbo explains what the correction does");
    NSCAssert(blockMissingDownload.hidden, @"No download action is needed once turbo is ready");
    [controller.window.appearance performAsCurrentDrawingAppearance:^{
        NSCAssert([windowPNG(controller) writeToFile:
            [directory stringByAppendingPathComponent:@"settings-light-transcription-live-correction-ready.png"]
            atomically:YES], @"Ready turbo preview must render");
    }];

    controller.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [controller.window.appearance performAsCurrentDrawingAppearance:^{
        [controller buildPage];
        [controller.window.contentView layoutSubtreeIfNeeded];
        NSSwitch *rowToggle = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"liveCorrectionToggle");
        NSCAssert(rowToggle && rowToggle.enabled && rowToggle.state == NSControlStateValueOn,
                  @"Dark appearance keeps the enabled switch on");
        NSCAssert([windowPNG(controller) writeToFile:
            [directory stringByAppendingPathComponent:@"settings-dark-transcription-live-correction-ready.png"]
            atomically:YES], @"Ready turbo dark preview must render");
    }];

    modelsPtr->models[1].state = ASCOLTO_MODEL_MISSING;
    modelsPtr->revision++;
    [controller.window.appearance performAsCurrentDrawingAppearance:^{
        [controller buildPage];
        [controller.window.contentView layoutSubtreeIfNeeded];
        NSSwitch *rowToggle = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"liveCorrectionToggle");
        NSCAssert(rowToggle && !rowToggle.enabled && rowToggle.state == NSControlStateValueOff,
                  @"Removing turbo disables the switch in dark appearance too");
        NSCAssert([windowPNG(controller) writeToFile:
            [directory stringByAppendingPathComponent:@"settings-dark-transcription-live-correction-missing.png"]
            atomically:YES], @"Missing turbo dark preview must render");
    }];

    if (previousLanguage) setenv("ASCOLTO_UI_LANGUAGE", savedLanguage, 1);
    else setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSString *directory = @(argv[1]);
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
        NSMenu *(^menu)(NSString*) = ^NSMenu*(NSString *title) {
            NSMenu *result = [[NSMenu alloc] initWithTitle:title];
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"System default" action:nil keyEquivalent:@""];
            item.state = NSControlStateValueOn; [result addItem:item]; return result;
        };
        SettingsPreviewTarget *target = [[SettingsPreviewTarget alloc] init];
        __block ascolto_local_models_snapshot_t localModels = {0};
        snprintf(localModels.selected,sizeof(localModels.selected),"whistle");localModels.available_bytes=32000000000ULL;
        const char *ids[]={"whistle", "whisper-turbo-q5", "parakeet-v3-q8", "qwen3-asr-1.7b", "nemotron-3.5-q8", "nemotron-3.5-bf16-ssd", "cohere-transcribe-2.0-nano", "cohere-transcribe-2.0"};
        const char *names[]={"Whistle", "Whisper large-v3-turbo Q5", "Parakeet TDT v3", "Qwen3-ASR 1.7B", "Nemotron 3.5 Transcribe Q8_0", "Nemotron 3.5 Transcribe BF16 SSD", "Cohere Transcribe 2 Nano", "Cohere Transcribe 2 (2B)"};
        const char *descriptions[]={
    "Current baseline. Lower agreement in our sample; very lightweight.",
    "Closest to the cloud reference in our Italian sample.",
    "Good agreement in our sample, with very low processing delay.",
    "Good agreement in our sample. Uses more memory than the other options.",
    "8-bit Q8_0 decoder with F16 audio encoder and a bounded SSD expert cache. Native CPU/Metal.",
    "Original BF16 weights with a bounded SSD expert cache. Experimental: high processing delay. Installation temporarily needs about 134 GB.",
    "450M-parameter multilingual model for verbatim transcription.",
    "2B-parameter multilingual model for verbatim transcription."};
        const char *hints[]={"Default · included · 17 MB", "Best test agreement", "Speed / quality balance", "CPU option · about 7 GB memory", "Q8_0 · SSD cache 4 GiB · CPU / Metal", "BF16 · SSD cache 4 GiB · high delay", "Language hints · no keyword prompts", "Language hints · no keyword prompts"};
        const uint64_t sizes[]={0,574041195ULL,940663680ULL,4703112789ULL,36675056006ULL,
                                67496016428ULL,913964098ULL,4296640250ULL};
        for(int i=0;i<ASCOLTO_LOCAL_MODEL_COUNT;i++){snprintf(localModels.models[i].id,40,"%s",ids[i]);snprintf(localModels.models[i].name,80,"%s",names[i]);snprintf(localModels.models[i].description,160,"%s",descriptions[i]);snprintf(localModels.models[i].hint,64,"%s",hints[i]);localModels.models[i].state=i?ASCOLTO_MODEL_MISSING:ASCOLTO_MODEL_INCLUDED;localModels.models[i].selected=i==0;localModels.models[i].bytes=sizes[i];}
        __block NSInteger microphonePermission = ASCOLTO_PERMISSION_GRANTED;
        __block NSInteger audioPermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        __block NSInteger accessibilityPermission = ASCOLTO_PERMISSION_GRANTED;
        __block NSInteger calendarPermission = ASCOLTO_PERMISSION_DENIED;
        __block NSDictionary *localQueueFixture = nil;
        __block NSString *localQueueActionCalled = nil;
        __block NSInteger localQueueJob = 0;
        __block NSString *lastModelAction = nil;
        __block NSString *lastModelId = nil;
        __block NSMenu* languageMenuFixture = nil;
        __block NSMenu* speakersMenuFixture = nil;
        __block NSMenu* micMenuFixture = nil;
        AscoltoSettingsWindow *controller = [[AscoltoSettingsWindow alloc] initWithOptions:^NSDictionary* {
            return @{@"localModelsFixture":[NSData dataWithBytes:&localModels length:sizeof(localModels)], @"config": @"/tmp/ascolto-settings-preview/config.json", @"output": @"~/Documents/Ascolto", @"automatic": @YES, @"imageClipboard": @NO, @"currentCallImages": @{@"imageClipboard": @YES}, @"saveAudio": @YES, @"liveCorrection": @YES, @"cloudRecap": @NO, @"tts": @NO, @"busy": @NO,
                     @"microphonePermission": @(microphonePermission), @"audioCapturePermission": @(audioPermission), @"audioCapturePermissionChecking": @(gAudioPermissionChecking),
                     @"accessibilityPermission": @(accessibilityPermission), @"calendarPermission": @(calendarPermission),
                     @"localQueue": ^NSDictionary* { return localQueueFixture ?: @{}; },
                     @"localQueueAction": ^(NSString* action, NSNumber* job) { localQueueActionCalled = action; localQueueJob = job.integerValue; },
                     @"localModelAction": ^(NSString* action, NSString* modelId) {
                         lastModelAction = action; lastModelId = modelId;
                         if ([action isEqual:@"use"]) {
                             snprintf(localModels.selected, sizeof(localModels.selected), "%s", modelId.UTF8String);
                             for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; i++) {
                                 localModels.models[i].selected = !strcmp(localModels.models[i].id, modelId.UTF8String);
                             }
                         } else if ([action isEqual:@"remove"]) {
                             for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; i++) {
                                 if (!strcmp(localModels.models[i].id, modelId.UTF8String)) {
                                     localModels.models[i].state = ASCOLTO_MODEL_MISSING;
                                 }
                             }
                         } else if ([action isEqual:@"download"]) {
                             for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; i++) {
                                 if (!strcmp(localModels.models[i].id, modelId.UTF8String)) {
                                     localModels.models[i].state = ASCOLTO_MODEL_READY;
                                 }
                             }
                         }
                     },
                     @"languageMenu": languageMenuFixture ?: menu(@"Language"),
                     @"speakersMenu": speakersMenuFixture ?: menu(@"Speakers"),
                     @"micMenu": micMenuFixture ?: menu(@"Microphone")};
        } target:target];
        NSCAssert([[controller valueForKey:@"category"] isEqual:@"Call"], @"The shared window opens on Call, not on Home");
        NSDictionary *profile = @{@"connected": @YES, @"model": @"fixture-model", @"models": @[@{@"id": @"fixture-model", @"name": @"Available model from provider"}], @"transcription_models":@[@{@"id":@"fixture-stt",@"name":@"Dedicated STT model from OpenRouter"}]};
        NSMutableDictionary *openai = [profile mutableCopy]; openai[@"account_label"] = @"person@example.com · abc123"; openai[@"account_id"] = @"fixture-account";
        NSDictionary *fixture = @{@"automatic_recaps": @NO, @"selected_provider": @"openrouter", @"language": @"Italian", @"runtime_ready": @YES,
            @"transcription": @{@"model":@"fixture-stt",@"enabled":@NO,@"cloud_audio_opt_in":@YES},
            @"profiles": @{@"opencode-zen": profile, @"opencode-go": profile, @"openrouter": profile, @"openai": openai},
            @"accounts": @[@{@"id": @"fixture-account", @"label": @"person@example.com · abc123"}]};
        [controller setValue:fixture forKey:@"settings"];
        [controller.window orderFront:nil];
        for (NSString *appearanceName in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
            controller.window.appearance = [NSAppearance appearanceNamed:appearanceName];
            NSString *theme = [appearanceName isEqual:NSAppearanceNameAqua] ? @"light" : @"dark";
            for (NSString *category in @[@"General", @"Permissions", @"AI providers", @"Transcription", @"Live translation", @"Advanced"]) {
                NSArray *providers = [category isEqual:@"AI providers"] ? @[@"opencode-zen", @"opencode-go", @"openrouter", @"openai"] : @[@"opencode-zen"];
                for (NSString *provider in providers) {
                    [controller setValue:category forKey:@"category"]; [controller setValue:provider forKey:@"provider"];
                    [controller.window.appearance performAsCurrentDrawingAppearance:^{
                        [controller buildPage];
                        [controller.window.contentView layoutSubtreeIfNeeded];
                        [controller.window displayIfNeeded];
                        NSData *png = windowPNG(controller);
                        NSString *name = [NSString stringWithFormat:@"settings-%@-%@-%@.png", theme, [category stringByReplacingOccurrencesOfString:@" " withString:@"-"], provider];
                        NSCAssert([png writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES], @"Native preview must render");
                        if ([provider isEqual:@"openai"]) {
                            verifySignInButton(controller, directory, theme);
                            NSMutableDictionary *disconnected = [fixture mutableCopy];
                            disconnected[@"accounts"] = @[];
                            disconnected[@"profiles"] = @{@"openai": @{@"connected": @NO}};
                            [controller setValue:disconnected forKey:@"settings"];
                            [controller buildPage];
                            verifySignInButton(controller, directory, [theme stringByAppendingString:@"-disconnected"]);
                            [controller setValue:fixture forKey:@"settings"];
                        }
                        if ([category isEqual:@"General"]) {
                            NSPopUpButton *language = (NSPopUpButton *)viewWithIdentifier([controller valueForKey:@"page"], @"interfaceLanguage");
                            NSSwitch *monitoring = (NSSwitch *)viewWithIdentifier([controller valueForKey:@"page"], @"automaticMonitoring");
                            NSButton *change = (NSButton *)viewWithIdentifier([controller valueForKey:@"page"], @"changeCallFolder");
                            NSButton *introduction = (NSButton *)viewWithIdentifier([controller valueForKey:@"page"], @"showIntroduction");
                            NSCAssert(language && language.numberOfItems == 3, @"General holds the interface language choice");
                            NSCAssert(monitoring && monitoring.state == NSControlStateValueOn, @"General holds automatic monitoring");
                            NSCAssert(change.action == NSSelectorFromString(@"onChangeOutputFolder:"), @"General changes the call folder");
                            NSCAssert(introduction.action == NSSelectorFromString(@"onShowOnboarding:"), @"General replays the introduction");
                            NSCAssert(!viewHasLegacyControls([controller valueForKey:@"page"]), @"General has no legacy controls");
                        }
                    }];
                }
            }
        }
        [controller setValue:@"Transcription" forKey:@"category"];
        [controller.window setContentSize:NSMakeSize(1080,820)];
        [controller openModelSheet:nil];
        for(NSString *theme in @[@"light",@"dark"]){
            controller.window.appearance=[NSAppearance appearanceNamed:[theme isEqual:@"light"]?NSAppearanceNameAqua:NSAppearanceNameDarkAqua];
            for(NSString *state in @[@"initial",@"downloading",@"ready-retry",@"recording",@"unsupported",@"cloud",@"nemotron-ready",@"nemotron-downloading",@"bf16-ready",@"bf16-preparing",@"bf16-error",@"q8-ready",@"q8-downloading"]){
                [controller setValue:@([state isEqual:@"cloud"]?1:0) forKey:@"transcriptionTab"];
                snprintf(localModels.selected,40,"%s",[state isEqual:@"ready-retry"]?"whisper-turbo-q5":"whistle");
                localModels.models[0].selected=![state isEqual:@"ready-retry"];localModels.models[1].selected=[state isEqual:@"ready-retry"];
                localModels.models[1].state=[state isEqual:@"downloading"]?ASCOLTO_MODEL_DOWNLOADING:ASCOLTO_MODEL_READY;
                localModels.models[1].transferred=210000000;
                localModels.models[2].state=ASCOLTO_MODEL_READY;
                localModels.models[3].state=ASCOLTO_MODEL_ERROR;
                [controller setValue:@0 forKey:@"nemotronBits"];
                localModels.models[4].selected=NO; localModels.models[4].state=ASCOLTO_MODEL_MISSING;
                localModels.models[4].selected=NO;
                localModels.models[4].state=ASCOLTO_MODEL_MISSING;
                localModels.models[5].selected=NO;
                localModels.models[5].state=ASCOLTO_MODEL_MISSING;
                localModels.models[5].message[0]=0;
                snprintf(localModels.models[3].message,256,"Download interrupted. Check connection and retry.");
                if([state isEqual:@"unsupported"]){localModels.models[3].state=ASCOLTO_MODEL_UNSUPPORTED;snprintf(localModels.models[3].message,256,"Native runtime is unavailable in this build. Install a build with local model support.");}
                if([state isEqual:@"initial"]){for(int i=1;i<ASCOLTO_LOCAL_MODEL_COUNT;i++){localModels.models[i].state=ASCOLTO_MODEL_MISSING;localModels.models[i].message[0]=0;}}
                if([state hasPrefix:@"nemotron-"]){
                    localModels.models[4].state=[state isEqual:@"nemotron-ready"]?ASCOLTO_MODEL_READY:ASCOLTO_MODEL_DOWNLOADING;
                    localModels.models[4].transferred=9000000000ULL;
                    if([state isEqual:@"nemotron-ready"]){snprintf(localModels.selected,40,"nemotron-3.5-q8");localModels.models[0].selected=NO;localModels.models[1].selected=NO;localModels.models[4].selected=YES;}
                }
                if([state hasPrefix:@"bf16-"]){
                    [controller setValue:@16 forKey:@"nemotronBits"]; [controller setValue:@YES forKey:@"showExperimental"];
                    localModels.models[5].state=[state isEqual:@"bf16-ready"]?ASCOLTO_MODEL_READY:[state isEqual:@"bf16-preparing"]?ASCOLTO_MODEL_VERIFYING:ASCOLTO_MODEL_ERROR;
                    snprintf(localModels.models[5].message,256,"%s",[state isEqual:@"bf16-preparing"]?"Preparing native model files…":[state isEqual:@"bf16-error"]?"Not enough free disk space for this package. Free space and retry.":"Downloaded · verified");
                    if([state isEqual:@"bf16-ready"]){snprintf(localModels.selected,40,"nemotron-3.5-bf16-ssd");localModels.models[0].selected=NO;localModels.models[1].selected=NO;localModels.models[5].selected=YES;}
                }
                if([state hasPrefix:@"q8-"]){
                    [controller setValue:@8 forKey:@"nemotronBits"]; [controller setValue:@YES forKey:@"showExperimental"];
                    localModels.models[4].state=[state isEqual:@"q8-ready"]?ASCOLTO_MODEL_READY:ASCOLTO_MODEL_DOWNLOADING;
                    localModels.models[4].transferred=9000000000ULL;
                }
                snprintf(localModels.active,40,"%s",[state isEqual:@"recording"]?"whisper-turbo-q5":"");localModels.models[1].active=[state isEqual:@"recording"];localModels.revision++;
                [controller.window.appearance performAsCurrentDrawingAppearance:^{[controller buildPage];if([state hasPrefix:@"nemotron-"]||[state hasPrefix:@"bf16-"]||[state hasPrefix:@"q8-"]){NSView *rows=[controller valueForKey:@"localRows"];[rows scrollRectToVisible:NSMakeRect(0,0,rows.bounds.size.width,88)];} [controller.window displayIfNeeded];NSString *name=[NSString stringWithFormat:@"local-models-%@-%@.png",theme,state];NSCAssert([windowPNG(controller) writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES],@"Local model preview must render");}];
            }
        }
        [controller setValue:@0 forKey:@"transcriptionTab"];
        [controller setValue:@8 forKey:@"nemotronBits"]; [controller setValue:@YES forKey:@"showExperimental"]; [controller buildPage];
        for(NSNumber* bits in @[@8,@16,@8]) {
            NSView* rows=[controller valueForKey:@"localRows"];
            NSSegmentedControl* precision=nil; int headings=0;
            for(NSView* child in rows.subviews) {
                if([child.identifier isEqual:@"nemotronPrecision"]) precision=(NSSegmentedControl*)child;
                if([child isKindOfClass:NSTextField.class] && [[(NSTextField*)child stringValue] isEqual:@"Nemotron 3.5 Transcribe"]) headings++;
            }
            NSCAssert(headings==1 && precision.segmentCount==2,@"One Nemotron card with two precisions");
            precision.selectedSegment=bits.intValue==8?0:1;
            [NSApp sendAction:precision.action to:precision.target from:precision];
            NSString* suffix=[@":" stringByAppendingString:@(ascolto_nemotron_id(bits.intValue))];
            BOOL matchingAction=NO;
            for(NSView* child in rows.subviews) if([child isKindOfClass:NSButton.class] && [child.identifier hasSuffix:suffix]) matchingAction=YES;
            NSCAssert(matchingAction,@"Actions follow the displayed precision");
            NSCAssert(!strcmp(localModels.selected,"whistle"),@"Browsing precision does not activate a model");
        }
        [controller closeModelSheet:nil];
        /* Two-destination shell: Call opens by default and only Call plus
           Settings sit at the top level; settings pages are indented below. */
        for (NSString *theme in @[@"light", @"dark"]) {
            controller.window.appearance = [NSAppearance appearanceNamed:[theme isEqual:@"light"] ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
            [controller setValue:@"Call" forKey:@"category"];
            [controller.window.appearance performAsCurrentDrawingAppearance:^{
                [controller buildPage];
                [controller.window.contentView layoutSubtreeIfNeeded];
                [controller.window displayIfNeeded];
                NSCAssert(controller.window.contentView.bounds.size.width > 800, @"Shell section keeps the shared window");
                NSData *png = windowPNG(controller);
                NSString *name = [NSString stringWithFormat:@"settings-%@-call.png", theme];
                NSCAssert([png writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES], @"Call preview must render");
            }];
        }
        NSArray *navigation = [controller valueForKey:@"navigationButtons"];
        NSArray *identifiers = [navigation valueForKey:@"identifier"];
        NSCAssert(navigation.count == 8, @"Sidebar holds Call, Settings and the six settings pages");
        NSCAssert(![identifiers containsObject:@"Recording"], @"Recording page is absent from sidebar");
        NSCAssert(![identifiers containsObject:@"Home"], @"There is no Home destination");
        NSCAssert([identifiers containsObject:@"Call"] && [identifiers containsObject:@"Settings"], @"Call and Settings are the top level");
        NSCAssert([[controller valueForKey:@"category"] isEqual:@"Call"], @"The window opens on Call");
        NSStackView *pageNavigation = [controller valueForKey:@"pageNavigation"];
        NSView *sidebar = [controller valueForKey:@"sidebar"];
        [sidebar layoutSubtreeIfNeeded];
        NSButton *callButton = navigation.firstObject;
        NSTextField *subtitleLabel = nil;
        for (NSView *view in sidebar.subviews)
            if ([view isKindOfClass:NSTextField.class] && [[(NSTextField *)view stringValue] isEqual:@"on this Mac"]) subtitleLabel = (NSTextField *)view;
        NSCAssert(subtitleLabel != nil, @"Sidebar keeps the Mac subtitle");
        NSRect callFrame = [callButton convertRect:callButton.bounds toView:sidebar];
        NSRect subtitleFrame = [subtitleLabel convertRect:subtitleLabel.bounds toView:sidebar];
        NSCAssert(!NSIntersectsRect(callFrame, subtitleFrame), @"Navigation must not overlap the brand block");
        NSCAssert(NSWidth(sidebar.bounds) > 219 && NSWidth(sidebar.bounds) < 221, @"Sidebar keeps the redesigned width");
        NSCAssert(callFrame.size.height >= 30, @"Navigation rows keep a native target");
        NSCAssert(pageNavigation.hidden, @"Settings pages stay hidden while Call is open");

        /* Required permissions: the banner and the Settings badge appear only
           while one is missing, and the badge counts required ones. */
        id calls = [controller valueForKey:@"calls"];
        NSView *banner = [calls valueForKey:@"banner"];
        NSView *settingsBadge = [controller valueForKey:@"settingsBadge"];
        NSTextField *settingsBadgeCount = [controller valueForKey:@"settingsBadgeCount"];
        NSCAssert(!banner.hidden, @"A missing required permission shows the setup banner");
        NSCAssert(!settingsBadge.hidden && settingsBadgeCount.integerValue == 1, @"The Settings badge counts one missing permission");
        NSCAssert(containsLabel(banner, @"System audio is missing"), @"The banner names the missing permission");
        microphonePermission = ASCOLTO_PERMISSION_GRANTED;
        audioPermission = ASCOLTO_PERMISSION_GRANTED;
        [controller refreshNativeValues];
        [calls performSelector:@selector(refreshSetup)];
        NSCAssert(banner.hidden && settingsBadge.hidden, @"Banner and badge disappear once required permissions are granted");
        microphonePermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        audioPermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        [controller refreshNativeValues];
        [calls performSelector:@selector(refreshSetup)];
        NSCAssert(!banner.hidden && !settingsBadge.hidden && settingsBadgeCount.integerValue == 2, @"The badge counts both missing required permissions");
        microphonePermission = ASCOLTO_PERMISSION_GRANTED;
        audioPermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        [controller refreshNativeValues];
        [calls performSelector:@selector(refreshSetup)];

        verifySettingsShell(controller, directory, ^(NSInteger mic, NSInteger audio, NSInteger ax, NSInteger calendar) {
            microphonePermission = mic; audioPermission = audio;
            accessibilityPermission = ax; calendarPermission = calendar;
        });
        verifyTranscriptionSettings(controller, directory, &localModels, ^(NSMenu* l, NSMenu* s, NSMenu* m) {
            languageMenuFixture = l; speakersMenuFixture = s; micMenuFixture = m;
        });
        verifyAdvancedSettings(controller, directory,
            ^(NSDictionary *queue) { localQueueFixture = queue; },
            ^NSString* { return localQueueActionCalled; },
            ^NSInteger { return localQueueJob; });
        verifyTranslationSettings(controller, directory);
        verifySummariesSettings(controller, directory);
        verifyLiveCorrectionSettings(controller, directory, &localModels,
            ^NSString* { return [NSString stringWithFormat:@"%@:%@", lastModelAction ?: @"", lastModelId ?: @""]; });

        [controller setValue:@"General" forKey:@"category"];
        [controller buildPage];
        NSCAssert(!pageNavigation.hidden, @"Settings pages are indented under Settings while one is open");
        NSCAssert([[[controller valueForKey:@"brandLabel"] stringValue] isEqual:@"Ascolto"], @"The sidebar brand stays the same in Settings");
        NSCAssert([subtitleLabel.stringValue isEqual:@"on this Mac"], @"The sidebar subtitle stays the same in Settings");

        setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
        [controller setValue:@"Call" forKey:@"category"];
        [controller buildPage];
        [controller.window display];
        NSTextField *search = [(id)calls valueForKey:@"search"];
        NSString *placeholder = search.placeholderAttributedString.string ?: search.placeholderString;
        NSCAssert([placeholder isEqual:@"Cerca nelle call"], @"Italian copy follows the selected interface language");
        setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
        [controller buildPage];
        placeholder = search.placeholderAttributedString.string ?: search.placeholderString;
        NSCAssert([placeholder isEqual:@"Search calls"], @"English copy follows the selected interface language");
        [controller.window orderOut:nil];
        puts("Native AppKit Settings preview: PASS (all categories, provider profiles, Call shell, banner/badge, Permissions statuses and badge count, General language/folder/monitoring/introduction, IT/EN, light/dark; no legacy controls, credentials or network)");
    }
    return 0;
}
