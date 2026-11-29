#import <Cocoa/Cocoa.h>
#import "../src/macos/activity.h"
#import "../src/macos/settings.h"
#import "../src/macos/theme.h"
#import "../src/macos/strings.h"
#include "ascolto/retranscribe.h"

/* This page never prepares audio: a failed transcription hands the call to the
 * detail sheet. The seam is mocked only to satisfy the link. */
int ascolto_retranscribe_enqueue(const char* config, const ascolto_local_models_snapshot_t* catalog,
    int64_t source, const char* model, const char* language, bool (*cancelled)(void*), void* context,
    int64_t* job, char* error, size_t cap) {
    (void)config; (void)catalog; (void)source; (void)model; (void)language; (void)cancelled; (void)context;
    (void)job; (void)cap;
    snprintf(error, cap, "invalid_request");
    return 21;
}

/* The page is driven through the real shared window; the worker is replaced at
 * the one seam that runs it, so no provider, network or archive is touched. */
@interface AscoltoActivityViewController (Testing)
- (void)render;
- (void)runRequest:(NSDictionary*)request mutation:(BOOL)mutation;
- (NSString*)buildDiagnosticsReport;
@end

@interface ActivityFixtureWindow : AscoltoActivityViewController
@property (nonatomic, copy) void (^onRequest)(NSDictionary* request, BOOL mutation);
@end

@implementation ActivityFixtureWindow
- (void)runRequest:(NSDictionary*)request mutation:(BOOL)mutation {
    if (self.onRequest) {
        self.onRequest(request, mutation);
        return;
    }
    (void)request; (void)mutation;
}
@end

static BOOL containsText(NSView* view, NSString* text) {
    if ([view isKindOfClass:NSTextField.class] && [[(NSTextField*)view stringValue] containsString:text]) return YES;
    if ([view isKindOfClass:NSButton.class] && [[(NSButton*)view title] containsString:text]) return YES;
    for (NSView* child in view.subviews) if (containsText(child, text)) return YES;
    return NO;
}

static NSButton* findButton(NSView* view, NSString* title) {
    if ([view isKindOfClass:NSButton.class] && [[(NSButton*)view title] isEqual:title]) return (NSButton*)view;
    for (NSView* child in view.subviews) {
        NSButton* found = findButton(child, title);
        if (found) return found;
    }
    return nil;
}

static NSData* windowPNG(AscoltoSettingsWindow* controller) {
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
    [[AscoltoTheme surface] setFill];
    NSRectFill(NSMakeRect(0, 0, size.width, size.height));
    [left drawInRect:NSMakeRect(0, size.height - NSHeight(sidebar.bounds), NSWidth(sidebar.bounds), NSHeight(sidebar.bounds))];
    [right drawInRect:NSMakeRect(NSWidth(sidebar.bounds), size.height - NSHeight(page.bounds), NSWidth(page.bounds), NSHeight(page.bounds))
             fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    [NSGraphicsContext restoreGraphicsState];
    return [out representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

static NSDictionary* boardRow(NSNumber* identifier, NSString* title, NSTimeInterval started,
                              NSString* state, NSString* status, NSArray* operations,
                              NSArray* attempts, NSNumber* attention, NSDictionary* retry,
                              NSDictionary* local) {
    NSMutableDictionary* row = [@{@"id": identifier, @"title": title, @"label": title,
        @"started_at_ms": @(started), @"state": state, @"status": status,
        @"turn_count": @12, @"needs_attention": attention, @"operations": operations,
        @"attempts": attempts, @"retry_request": retry ?: NSNull.null} mutableCopy];
    if (local) row[@"local_transcription"] = local;
    return row;
}

int main(int argc, const char** argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSString* output = argc > 1 ? @(argv[1]) : @"build/activity-previews";
        [[NSFileManager defaultManager] createDirectoryAtPath:output withIntermediateDirectories:YES attributes:nil error:NULL];

        ActivityFixtureWindow* controller = [[ActivityFixtureWindow alloc] initWithConfig:@"/tmp/ascolto-activity-fixture/config.json"];
        [controller stopRefreshing];

        AscoltoSettingsWindow* host = [[AscoltoSettingsWindow alloc] initWithOptions:^NSDictionary* {
            return @{@"config": @"/tmp/ascolto-activity-fixture/config.json"};
        } target:nil];
        [host stopActivityRefresh];
        [host setValue:controller forKey:@"activity"];
        [host showActivity];

        NSWindow* originalWindow = host.window;
        NSCAssert(NSApp.activationPolicy == NSApplicationActivationPolicyRegular,
                  @"An open main window must be available to the Dock and Command-Tab");
        NSCAssert(controller.view.window == originalWindow,
                  @"Activity & diagnostics must be embedded in the single app window");

        /* Fixture data matching board 08b. Titles arrive in the snapshot, so
         * the list never reads the archive on the main thread. */
        NSCalendar* calendar = NSCalendar.currentCalendar;
        NSDate* today = NSDate.date;
        NSDateComponents* components = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:today];
        components.hour = 14; components.minute = 56;
        NSTimeInterval today1456 = [calendar dateFromComponents:components].timeIntervalSince1970 * 1000.0;
        components.hour = 11; components.minute = 19;
        NSTimeInterval today1119 = [calendar dateFromComponents:components].timeIntervalSince1970 * 1000.0;
        NSDate* yesterday = [calendar dateByAddingUnit:NSCalendarUnitDay value:-1 toDate:today options:0];
        components = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:yesterday];
        components.hour = 9; components.minute = 26;
        NSTimeInterval yesterday0926 = [calendar dateFromComponents:components].timeIntervalSince1970 * 1000.0;
        components.hour = 17; components.minute = 18;
        NSTimeInterval yesterday1718 = [calendar dateFromComponents:components].timeIntervalSince1970 * 1000.0;

        NSDictionary* recapAttempt = @{@"id": @1, @"task": @"recap", @"phase": @"final", @"attempt": @1,
            @"status": @"completed", @"provider": @"openrouter", @"model": @"anthropic/claude-sonnet",
            @"queued_at_ms": @(today1456 - 5000), @"started_at_ms": @(today1456 - 4000),
            @"finished_at_ms": @(today1456), @"elapsed_ms": @4000, @"progress_events": @[]};
        NSDictionary* row1 = boardRow(@101, @"Design review", today1456 - 3600000, @"completed", @"ready",
            @[@{@"task": @"transcript", @"status": @"ready"}, @{@"task": @"recap", @"status": @"ready"}],
            @[recapAttempt], @NO, nil,
            @{@"can_retranscribe": @YES, @"language": @"it", @"versions": @[@{@"state": @"completed", @"created_at_ms": @(today1456 - 3600000)}]});

        NSDictionary* failedAttempt = @{@"id": @2, @"task": @"transcription", @"phase": @"final", @"attempt": @1,
            @"status": @"failed", @"provider": @"openrouter", @"model": @"whisper-large-v3",
            @"error_code": @"network_error", @"reason": @"The provider could not be reached.",
            @"queued_at_ms": @(yesterday0926 - 8000), @"started_at_ms": @(yesterday0926 - 7000),
            @"finished_at_ms": @(yesterday0926), @"elapsed_ms": @7000, @"progress_events": @[]};
        /* The snapshot's retry_request is a recap request even when the failed
         * operation was a transcription. It must never be sent for it. */
        NSDictionary* row2 = boardRow(@102, @"Standup", yesterday0926 - 1800000, @"completed", @"needs_attention",
            @[@{@"task": @"transcription", @"status": @"failed"}], @[failedAttempt], @YES,
            @{@"action": @"recap", @"session_id": @102, @"expected_provider": @"openrouter", @"expected_model": @"whisper-large-v3"},
            @{@"can_retranscribe": @YES, @"language": @"it", @"versions": @[]});

        NSDictionary* runningAttempt = @{@"id": @3, @"task": @"translation", @"phase": @"live", @"attempt": @1,
            @"status": @"running", @"provider": @"apple", @"model": @"system",
            @"queued_at_ms": @(yesterday1718 - 2000), @"started_at_ms": @(yesterday1718), @"progress_events": @[]};
        NSDictionary* row3 = boardRow(@103, @"Demo cliente", yesterday1718 - 900000, @"recording", @"running",
            @[@{@"task": @"translation", @"status": @"running"}], @[runningAttempt], @NO, nil, nil);

        NSDictionary* row4 = boardRow(@104, @"Sync prodotto", today1119, @"completed", @"ready",
            @[@{@"task": @"transcript", @"status": @"ready"}], @[], @NO, nil,
            @{@"can_retranscribe": @YES, @"language": @"it",
              @"versions": @[@{@"job_id": @9, @"state": @"completed", @"created_at_ms": @(today1119), @"model_id": @"whistle"}]});

        NSDictionary* snapshot = @{@"summary": @{@"total_calls": @4, @"needs_attention": @1, @"running": @1},
                                   @"calls": @[row1, row2, row3, row4]};
        __block BOOL retried = NO;
        __block NSDictionary* sentRequest = nil;
        __block int64_t retranscriptionSession = 0;
        __block NSString* retranscriptionLanguage = nil;
        [controller setValue:snapshot forKey:@"snapshot"];
        /* Settings wires this before the page is shown; recovery needs it. */
        controller.openRetranscription = ^(int64_t sessionID, NSString* language, void (^completion)(BOOL, NSString*)) {
            (void)completion;
            retranscriptionSession = sessionID;
            retranscriptionLanguage = [language copy];
        };

        setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
        AscoltoSetUILanguage(@"it");
        [host showActivity];
        [controller render];

        NSCAssert(containsText(controller.view, @"Design review"), @"Row 1 title matches");
        NSCAssert(containsText(controller.view, @"Standup"), @"Row 2 title matches");
        NSCAssert(containsText(controller.view, @"Demo cliente"), @"Row 3 title matches");
        NSCAssert(containsText(controller.view, @"Sync prodotto"), @"Row 4 title matches");
        NSCAssert(containsText(controller.view, @"Completato"), @"Row 1 status 'Completato' matches");
        NSCAssert(containsText(controller.view, @"Non riuscita"), @"Row 2 status 'Non riuscita' matches");
        NSCAssert(containsText(controller.view, @"In corso"), @"Row 3 status 'In corso' matches");
        NSCAssert(containsText(controller.view, @"Completata"), @"Row 4 status 'Completata' matches");
        NSCAssert(containsText(controller.view, @"Riassunto · oggi 14:56"), @"Row 1 shows Riassunto · oggi 14:56");
        NSCAssert(containsText(controller.view, @"Trascrizione · ieri 09:26"), @"Row 2 shows Trascrizione · ieri 09:26");
        NSCAssert(containsText(controller.view, @"Traduzione · ieri 17:18"), @"Row 3 shows Traduzione · ieri 17:18");
        NSCAssert(containsText(controller.view, @"Trascrizione · oggi 11:19"), @"Row 4 shows Trascrizione · oggi 11:19");

        /* A failed transcription opens that call's local choice. */
        controller.onRequest = ^(NSDictionary* request, BOOL mutation) {
            (void)mutation;
            if ([request[@"action"] isEqual:@"recap"]) { retried = YES; sentRequest = request; }
        };
        NSButton* retry = findButton(controller.view, @"Riprova");
        NSCAssert(retry && retry.enabled, @"Failed work has 'Riprova' enabled");
        [retry performClick:nil];
        NSCAssert(!retried && retranscriptionSession == 102 && [retranscriptionLanguage isEqual:@"it"],
                  @"Riprova on a failed transcription opens the call's own choice, not the recap retry");

        /* A failed summary still retries through the recap request. */
        NSDictionary* summaryAttempt = @{@"id": @5, @"task": @"recap", @"phase": @"final", @"attempt": @1,
            @"status": @"failed", @"provider": @"openrouter", @"model": @"fixture/model",
            @"error_code": @"invalid_evidence", @"reason": @"Publication was blocked.",
            @"queued_at_ms": @(yesterday0926 - 3000), @"started_at_ms": @(yesterday0926 - 2000),
            @"finished_at_ms": @(yesterday0926), @"progress_events": @[]};
        NSDictionary* summaryRow = boardRow(@102, @"Standup", yesterday0926 - 1800000, @"completed", @"needs_attention",
            @[@{@"task": @"recap", @"status": @"failed"}], @[summaryAttempt], @YES,
            @{@"action": @"recap", @"session_id": @102, @"expected_provider": @"openrouter", @"expected_model": @"fixture/model"},
            @{@"can_retranscribe": @YES, @"language": @"it", @"versions": @[]});
        [controller setValue:@{@"summary": snapshot[@"summary"], @"calls": @[row1, summaryRow, row3, row4]} forKey:@"snapshot"];
        [controller render];
        retried = NO; sentRequest = nil; retranscriptionSession = 0;
        [findButton(controller.view, @"Riprova") performClick:nil];
        NSCAssert(retried && [sentRequest[@"action"] isEqual:@"recap"] && [sentRequest[@"session_id"] isEqual:@102],
                  @"A failed summary uses the recap retry request from the snapshot");

        /* A recorded completion whose saved output is gone is never green, and an
           unrecognised state is not presented as success either. */
        NSDictionary* lostAttempt = @{@"id": @6, @"task": @"recap", @"phase": @"final", @"attempt": @1,
            @"status": @"completed", @"output_ready": @NO, @"provider": @"openrouter", @"model": @"fixture/model",
            @"reason": @"The saved output is no longer readable.",
            @"queued_at_ms": @(today1456 - 3000), @"started_at_ms": @(today1456 - 2000),
            @"finished_at_ms": @(today1456), @"progress_events": @[]};
        NSDictionary* unknownAttempt = @{@"id": @7, @"task": @"transcription", @"phase": @"final", @"attempt": @1,
            @"status": @"mystery", @"output_ready": @YES, @"provider": @"openrouter", @"model": @"fixture/stt",
            @"queued_at_ms": @(today1456 - 3000), @"started_at_ms": @(today1456 - 2000),
            @"finished_at_ms": @(today1456), @"progress_events": @[]};
        NSDictionary* lostRow = boardRow(@105, @"Output perso", today1456, @"completed", @"needs_attention",
            @[@{@"task": @"recap", @"status": @"needs_attention"}], @[lostAttempt, unknownAttempt], @YES, nil,
            @{@"can_retranscribe": @NO, @"language": @"it", @"versions": @[]});
        [controller setValue:@{@"summary": snapshot[@"summary"], @"calls": @[lostRow, row1]} forKey:@"snapshot"];
        [controller render];
        NSArray* operations = [controller operationsForCall:@{@"id": @105, @"state": @"completed",
            @"attempts": @[lostAttempt, unknownAttempt], @"operations": @[], @"artifacts": @[],
            @"local_transcription": @{@"can_retranscribe": @NO, @"language": @"it", @"versions": @[]}}];
        NSCAssert(operations.count == 2, @"Both recorded attempts are described");
        for (NSDictionary* operation in operations)
            NSCAssert([operation[@"tone"] integerValue] == AscoltoToneRequired,
                      @"A completed attempt with missing output, or an unknown state, is never green");

        /* Running work is cancellable from the list when the worker offers it. */
        NSMutableDictionary* cancellableAttempt = [runningAttempt mutableCopy];
        cancellableAttempt[@"cancel_request"] = @{@"action": @"cancel_job", @"job_id": @3};
        [controller setValue:@{@"summary": snapshot[@"summary"],
                               @"calls": @[row1, row2, boardRow(@103, @"Demo cliente", yesterday1718 - 900000, @"recording",
                                                               @"running", @[@{@"task": @"translation", @"status": @"running"}],
                                                               @[cancellableAttempt], @NO, nil, nil), row4]}
                     forKey:@"snapshot"];
        [controller render];
        __block NSDictionary* cancelled = nil;
        controller.onRequest = ^(NSDictionary* request, BOOL mutation) {
            (void)mutation;
            if ([request[@"action"] isEqual:@"cancel_job"]) cancelled = request;
        };
        NSButton* cancel = findButton(controller.view, @"Annulla");
        NSCAssert(cancel && cancel.enabled, @"Running work with a cancellation path offers Annulla");
        [cancel performClick:nil];
        NSCAssert([cancelled[@"job_id"] isEqual:@3], @"Annulla sends the job id to the worker");

        [controller setValue:snapshot forKey:@"snapshot"];
        [controller render];

        /* Copied diagnostics cover every call and its attempts, with no audio,
         * transcript text or titles. */
        NSButton* copy = findButton(controller.view, @"Copia diagnostica");
        NSCAssert(copy && [copy.identifier isEqual:@"activityCopyDiagnostics"], @"Copia diagnostica is on the page");
        [NSPasteboard.generalPasteboard clearContents];
        [copy performClick:nil];
        NSString* copied = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        NSCAssert(copied.length > 0, @"Diagnostics text was copied");
        NSError* parseError = nil;
        NSDictionary* report = [NSJSONSerialization JSONObjectWithData:[copied dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&parseError];
        NSCAssert(!parseError && [report isKindOfClass:NSDictionary.class], @"Copied diagnostics are structured JSON");
        NSCAssert([report[@"calls"] count] == 4, @"Copied diagnostics cover all calls");
        NSDictionary* failedCopy = nil;
        for (NSDictionary* call in report[@"calls"]) if ([call[@"id"] isEqual:@102]) failedCopy = call;
        NSCAssert(failedCopy && [[failedCopy[@"attempts"] firstObject][@"error_code"] isEqual:@"network_error"],
                  @"Copied diagnostics include attempt technical details");
        NSCAssert(![copied containsString:@"Design review"] && ![copied containsString:@"Standup"],
                  @"Copied diagnostics carry no call titles");
        NSCAssert(![copied containsString:@".m4a"] && ![copied containsString:@"audio_m4a"],
                  @"Copied diagnostics carry no audio paths");
        NSCAssert(containsText(controller.view, @"La diagnostica non contiene audio né testo delle call."),
                  @"The page states what the copy contains");

        NSCAssert(!containsText(controller.view, @"All calls") && !containsText(controller.view, @"Needs attention") &&
                  !containsText(controller.view, @"Technical details") && !containsText(controller.view, @"Attempts"),
                  @"The old two-pane controls are gone");

        /* Italian light preview with the real page in the shared window. */
        [controller setValue:nil forKey:@"message"];
        host.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        [controller render];
        [host.window.appearance performAsCurrentDrawingAppearance:^{
            [host.window.contentView layoutSubtreeIfNeeded];
            [host.window displayIfNeeded];
            NSString* path = [output stringByAppendingPathComponent:@"activity-08b-light.png"];
            NSData* png = windowPNG(host);
            NSCAssert(png && [png writeToFile:path atomically:YES], @"Italian preview must render");
        }];

        /* English copy, then the dark preview. */
        setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
        AscoltoSetUILanguage(@"en");
        [host showActivity];
        [controller render];
        NSCAssert(containsText(controller.view, @"Completed") && containsText(controller.view, @"Failed") &&
                  containsText(controller.view, @"Running") && findButton(controller.view, @"Retry") &&
                  findButton(controller.view, @"Copy diagnostics"), @"English copy is complete");
        host.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        [controller render];
        [host.window.appearance performAsCurrentDrawingAppearance:^{
            [host.window.contentView layoutSubtreeIfNeeded];
            [host.window displayIfNeeded];
            NSString* path = [output stringByAppendingPathComponent:@"activity-08b-dark.png"];
            NSData* png = windowPNG(host);
            NSCAssert(png && [png writeToFile:path atomically:YES], @"Dark preview must render");
        }];

        NSCAssert((host.window.styleMask & NSWindowStyleMaskResizable) != 0,
                  @"The shared window must allow native resizing and zoom");
        NSCAssert((host.window.collectionBehavior & NSWindowCollectionBehaviorFullScreenPrimary) != 0,
                  @"The shared window must support native full screen");
        [host.window setContentSize:NSMakeSize(1280, 920)];
        [host.window.contentView layoutSubtreeIfNeeded];
        NSScrollView* viewport = [host valueForKey:@"pageScroll"];
        NSCAssert(fabs(NSWidth(viewport.frame) - (NSWidth(host.window.contentView.bounds) - 220)) < 2,
                  @"The content viewport must grow with the window");

        [host.window close];
        NSCAssert(NSApp.activationPolicy == NSApplicationActivationPolicyAccessory,
                  @"Closing the main window must restore menu-only operation");

        puts("Activity diagnostics AppKit: PASS (board 08b rows, call-own retranscription retry, recap retry, cancel, diagnostics without audio/text/titles, light/dark previews)");
    }
    return 0;
}
