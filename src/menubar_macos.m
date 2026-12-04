#include <signal.h>
#include <time.h>
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include "ascolto.h"
#include "ascolto/macos_control.h"
#import "macos/status_icon.h"
#import "macos/settings.h"
#import "macos/activity.h"
#import "macos/app_icon.h"
#import "macos/live_panel.h"
#import "theme.h"
#import "strings.h"
#import "onboarding.h"
#import "ready_notifier.h"
#import "macos/image_capture.h"
#import "macos/history.h"
#include "ascolto/ai_settings.h"
#include "ascolto/deferred.h"

static NSString* menu_text(const char* text) {
    return text ? ([NSString stringWithUTF8String:text] ?: @"") : @"";
}


@interface AscoltoStatusDotView : NSView
@property (nonatomic, strong) NSColor* dotColor;
@end

static const char* permission_state_name(ascolto_permission_state_t state) {
    switch (state) {
        case ASCOLTO_PERMISSION_GRANTED: return "granted";
        case ASCOLTO_PERMISSION_DENIED: return "denied";
        case ASCOLTO_PERMISSION_RESTRICTED: return "restricted";
        case ASCOLTO_PERMISSION_NOT_DETERMINED: return "undetermined";
    }
    return "unknown";
}

@implementation AscoltoStatusDotView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (!self.dotColor) return;
    [self.dotColor setFill];
    [[NSBezierPath bezierPathWithOvalInRect:self.bounds] fill];
}
@end

@interface AscoltoQuitConfirmPanel : NSPanel
@property (nonatomic, weak) id quitTarget;
@end

@implementation AscoltoQuitConfirmPanel
- (void)cancelOperation:(id)sender {
    if ([self.quitTarget respondsToSelector:@selector(cancelQuitAction:)]) {
        [self.quitTarget performSelector:@selector(cancelQuitAction:) withObject:sender];
    } else {
        [super cancelOperation:sender];
    }
}
@end

@interface AscoltoMenuController : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (nonatomic, assign) ascolto_live_app_t* app;
@property (nonatomic, assign) ascolto_macos_capture_t** capture;
@property (nonatomic, strong) NSStatusItem* statusItem;
@property (nonatomic, strong) AscoltoRecordingBadge* recordingBadge;
@property (nonatomic, strong) NSMenu* statusMenu;
@property (nonatomic, strong) NSTimer* refreshTimer;
@property (nonatomic, strong) dispatch_queue_t sessionQueue;
@property (nonatomic, assign) ascolto_control_t* control;
@property (nonatomic, strong) dispatch_queue_t deviceQueue;
@property (nonatomic, strong) NSData* deviceInventory;
@property (nonatomic, assign) BOOL deviceRefreshPending;
@property (nonatomic, assign) BOOL systemAudioRequestPending;
@property (nonatomic, assign) CFAbsoluteTime lastDeviceRefresh;
@property (nonatomic, assign) CFAbsoluteTime sessionActionStarted;
@property (nonatomic, assign) CFAbsoluteTime lastPendingLog;
@property (nonatomic, assign) BOOL sessionTransitionPending;
@property (nonatomic, assign) BOOL recordingTransitionPending;
@property (nonatomic, assign) BOOL terminationPending;
@property (nonatomic, assign) int smokeMainThreadTicks;
@property (nonatomic, assign) BOOL captureSmokeFailed;
@property (nonatomic, strong) AscoltoSettingsWindow* settingsWindow;
/* Says when a call recorded in this run is transcribed and its audio kept. */
@property (nonatomic, strong) AscoltoReadyNotifier* readyNotifier;
@property (nonatomic, strong) AscoltoImageCapture* imageCapture;
@property (nonatomic, assign) int64_t readyRecordingSession;
@property (nonatomic, strong) AscoltoLivePanel* livePanel;
@property (nonatomic, strong) AscoltoOnboardingController* onboarding;
@property (nonatomic, strong) NSDictionary* settingsMenus;
@property (nonatomic, assign) BOOL statusMenuTracking;
@property (nonatomic, strong) NSPanel* quitConfirmPanel;
@property (nonatomic, assign) BOOL quitConfirmationActive;
@property (nonatomic, assign) BOOL terminationConfirmed;
/* The test substitutes this: terminating for real would end its process. */
@property (nonatomic, copy) void (^requestTermination)(void);

@end

@implementation AscoltoMenuController

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessionQueue = dispatch_queue_create("com.cristianbianco.ascolto.session-actions", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (instancetype)initWithApp:(ascolto_live_app_t*)app {
    self = [super init];
    if (self) {
        _app = app;
        _sessionQueue = dispatch_queue_create("com.cristianbianco.ascolto.session-actions", DISPATCH_QUEUE_SERIAL);
        _deviceQueue = dispatch_queue_create("com.cristianbianco.ascolto.device-inventory", DISPATCH_QUEUE_SERIAL);
        /* A clock/title can overflow the menu bar's safe area on notched displays.
           Reserve one standard icon slot for every session state. */
        _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
        _statusMenu = [[NSMenu alloc] initWithTitle:@"Ascolto"];
        _statusMenu.delegate = self;
        _statusItem.menu = _statusMenu;
        _recordingBadge = [[AscoltoRecordingBadge alloc] initWithFrame:_statusItem.button.bounds];
        _recordingBadge.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _recordingBadge.hidden = YES;
        [_statusItem.button addSubview:_recordingBadge];

        [self rebuildMenu];
        [self prepareSettings];
        [self updateStatusBarTitle];
        [self refreshDeviceInventory];

        _refreshTimer = [NSTimer timerWithTimeInterval:0.5
                                                         target:self
                                                       selector:@selector(onTimerTick:)
                                                       userInfo:nil
                                                        repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_refreshTimer forMode:NSRunLoopCommonModes];
    }
    if (self) _control = ascolto_control_start(_app, _sessionQueue);
    return self;
}

- (void)openPrivacyPane:(NSString*)anchor {
    NSString* value = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:anchor];
    NSURL* url = [NSURL URLWithString:value];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)onTimerTick:(NSTimer*)timer {
    (void)timer;
    _smokeMainThreadTicks++;
    if (_settingsWindow.window.visible && !_statusMenuTracking) [self rebuildMenu];
    [_settingsWindow refreshNativeValues];
    [self updateStatusBarTitle];
    ascolto_live_snapshot_t liveSnapshot;
    ascolto_live_app_read_snapshot(_app, &liveSnapshot);
    /* The panel is the live transcript: translation only decides whether the
       turns carry a translation, never whether the panel may stay open. */
    if (self.livePanel && self.livePanel.panel.isVisible) [self.livePanel refresh];
    [self observeReadiness:&liveSnapshot];
    if (ascolto_macos_audio_capture_observed() &&
        ![NSUserDefaults.standardUserDefaults boolForKey:@"systemAudioHeard"])
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"systemAudioHeard"];
    if (_smokeMainThreadTicks == 1) {
        NSRect frame = _statusItem.button.window.frame;
        ascolto_diagnostic("Status item visible=%d image=%d frame=%.0f,%.0f,%.0f,%.0f",
                          _statusItem.isVisible, _statusItem.button.image != nil,
                          frame.origin.x, frame.origin.y, frame.size.width, frame.size.height);
        ascolto_diagnostic("System audio permission at launch state=%d",
                          (int)ascolto_macos_audio_capture_permission_state());
    }
    if (CFAbsoluteTimeGetCurrent() - _lastDeviceRefresh >= 5.0) [self refreshDeviceInventory];
    if (_sessionTransitionPending && CFAbsoluteTimeGetCurrent() - _lastPendingLog >= 5.0) {
        _lastPendingLog = CFAbsoluteTimeGetCurrent();
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(_app, &snapshot);
        ascolto_diagnostic("UI action pending age_ms=%.0f state=%d mic_samples=%lld",
                          (_lastPendingLog - _sessionActionStarted) * 1000.0,
                          snapshot.state, (long long)snapshot.mic_samples);
    }
}

/* The call that just stopped and the one being transcribed are watched until
 * the archive says they are ready; the notifier reads it off the main thread. */
- (void)observeReadiness:(const ascolto_live_snapshot_t*)snapshot {
    if (!self.readyNotifier) {
        NSString* config = menu_text(snapshot->config.config_path);
        if (!config.length) return;
        __weak AscoltoMenuController* weakSelf = self;
        AscoltoSetReadyNotificationHandler(^(int64_t sessionID) {
            AscoltoMenuController* current = weakSelf;
            if (current) [current.settingsWindow showCallForSession:sessionID];
        });
        self.readyNotifier = [[AscoltoReadyNotifier alloc] initWithConfigPath:config
            post:^(int64_t sessionID, NSString* title, BOOL failed) {
                AscoltoPostReadyNotification(sessionID, title, failed);
            }];
    }
    BOOL active = snapshot->state == ASCOLTO_STATE_RECORDING || snapshot->state == ASCOLTO_STATE_PAUSED ||
                  snapshot->state == ASCOLTO_STATE_STOPPING;
    if (active && snapshot->database_session > 0) {
        self.readyRecordingSession = snapshot->database_session;
    } else if (!active && self.readyRecordingSession > 0) {
        [self.readyNotifier watchSession:self.readyRecordingSession];
        self.readyRecordingSession = 0;
    }
    if (self.app->deferred_worker) {
        ascolto_deferred_snapshot_t queue = {0};
        ascolto_deferred_snapshot(self.app->deferred_worker, &queue);
        int64_t retried;
        while ((retried = ascolto_deferred_take_retry_session(self.app->deferred_worker)) > 0)
            [self.readyNotifier watchRetry:retried];
        if (queue.available && queue.processing && queue.session_id > 0)
            [self.readyNotifier watchSession:queue.session_id];
    }
    [self.readyNotifier poll];
    [self observeImages:snapshot];
}

/* Screenshots and clipboard images made during the call join its transcript. */
- (void)observeImages:(const ascolto_live_snapshot_t*)snapshot {
    if (!self.imageCapture) {
        NSString* config = menu_text(snapshot->config.config_path);
        if (!config.length) return;
        self.imageCapture = [[AscoltoImageCapture alloc] initWithConfigPath:config];
        __weak AscoltoMenuController* weakSelf = self;
        AscoltoSetImageNotificationHandler(^(int64_t sessionID, int64_t imageID) {
            AscoltoMenuController* current = weakSelf;
            if (current) [current.settingsWindow showCallForSession:sessionID revealImage:imageID];
        });
        self.imageCapture.added = ^(int64_t sessionID, int64_t imageID, AscoltoCapturedImage* image, BOOL notify) {
            if (!notify) return;
            AscoltoLoadImageNotificationInfo(config, sessionID, imageID, ^(NSString* title, NSString* path) {
                if (path.length) AscoltoPostImageNotification(nil, sessionID, imageID, title, image.source, path, image.date);
            });
        };
    }
    BOOL active = snapshot->state == ASCOLTO_STATE_RECORDING || snapshot->state == ASCOLTO_STATE_PAUSED;
    BOOL paused = snapshot->session_paused || snapshot->state == ASCOLTO_STATE_PAUSED;
    NSDate* started = nil;
    if (active && snapshot->session_start_s > 0) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double elapsed = MAX(0.0, (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot->session_start_s);
        started = [NSDate dateWithTimeIntervalSinceNow:-elapsed];
    }
    [self.imageCapture updateSession:active ? snapshot->database_session : 0 started:started paused:paused
                         screenshots:snapshot->config.image_screenshots clipboard:snapshot->config.image_clipboard
                              notify:snapshot->config.image_notifications];
}

- (void)refreshDeviceInventory {
    if (_deviceRefreshPending || _terminationPending) return;
    _deviceRefreshPending = YES;
    _lastDeviceRefresh = CFAbsoluteTimeGetCurrent();
    /* The main thread owns the cache. A stalled HAL query occupies only this
       queue; it cannot delay session actions, menu construction, or shutdown. */
    __weak AscoltoMenuController* weakSelf = self;
    dispatch_async(_deviceQueue, ^{
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        ascolto_diagnostic("Device inventory begin");
        ascolto_macos_device_info_t devices[32];
        int count = ascolto_macos_list_devices(devices, 32);
        NSData* inventory = count >= 0 ? [NSData dataWithBytes:devices length:(NSUInteger)count * sizeof(devices[0])] : nil;
        ascolto_diagnostic("Device inventory end duration_ms=%.0f count=%d",
                          (CFAbsoluteTimeGetCurrent() - started) * 1000.0, count);
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
            AscoltoMenuController* controller = weakSelf;
            if (!controller || controller.terminationPending) return;
            if (inventory) controller.deviceInventory = inventory;
            controller.deviceRefreshPending = NO;
            /* The next menu opening reads the new cache. Do not replace menu
               items while AppKit is tracking a user's selection. */
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    });
}

- (void)updateStatusBarTitle {
    if (!_app || !_statusItem.button) return;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    BOOL pending = _recordingTransitionPending || snapshot.state == ASCOLTO_STATE_STOPPING;
    BOOL sessionPaused = snapshot.session_paused || snapshot.state == ASCOLTO_STATE_PAUSED;
    BOOL recording = !pending && snapshot.state == ASCOLTO_STATE_RECORDING;
    NSImage* icon = ascolto_status_icon(recording && !sessionPaused, sessionPaused, pending);
    _statusItem.button.image = icon;
    _statusItem.button.imagePosition = NSImageOnly;
    _statusItem.button.title = @"";
    _recordingBadge.hidden = !recording || sessionPaused;
    _recordingBadge.needsDisplay = YES;
    char title_buf[64];
    ascolto_live_app_format_statusbar(_app, title_buf, sizeof(title_buf));
    NSString* status = _sessionTransitionPending ? @"Ascolto…" : [NSString stringWithUTF8String:title_buf];
    _statusItem.button.toolTip = [NSString stringWithFormat:@"Ascolto · %@", status];
    [_statusItem.button setAccessibilityLabel:@"Ascolto"];
    [_statusItem.button setAccessibilityValue:status];
}

- (void)menuWillOpen:(NSMenu*)menu {
    (void)menu;
    _statusMenuTracking = YES;
    [self rebuildMenu];
    if (CFAbsoluteTimeGetCurrent() - _lastDeviceRefresh >= 2.0) [self refreshDeviceInventory];
}

- (void)menuDidClose:(NSMenu*)menu { (void)menu; _statusMenuTracking = NO; }

- (NSMenuItem*)itemWithTitle:(NSString*)title action:(SEL)action key:(NSString*)key {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    item.target = self;
    return item;
}

- (void)rebuildMenu {
    [_statusMenu removeAllItems];
    _statusMenu.minimumWidth = 280;

    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    ascolto_local_models_snapshot_t localModels = {0};
    ascolto_local_models_snapshot(_app->local_models, &localModels);
    const ascolto_model_snapshot_t* selectedModel = NULL;
    for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; ++i)
        if (!strcmp(localModels.models[i].id, localModels.selected)) selectedModel = &localModels.models[i];
    ascolto_app_state_t st = snapshot.state;
    BOOL deferred = _app->deferred_worker != NULL;
    BOOL modelLoading = !deferred && localModels.loading[0] != 0;
    BOOL modelChecking = !deferred && selectedModel && selectedModel->state == ASCOLTO_MODEL_CHECKING;
    BOOL pending = _sessionTransitionPending || st == ASCOLTO_STATE_STOPPING || modelLoading;
    BOOL recording = (st == ASCOLTO_STATE_RECORDING);
    BOOL paused = (st == ASCOLTO_STATE_PAUSED) ||
                   (snapshot.session_paused && st == ASCOLTO_STATE_RECORDING);

    BOOL micGranted = (snapshot.microphone_permission == ASCOLTO_PERMISSION_GRANTED);
    BOOL audioCaptureGranted = (snapshot.audio_capture_permission == ASCOLTO_PERMISSION_GRANTED);
    BOOL permissionMissing = (!micGranted || !audioCaptureGranted);

    /* Header: state first, details second. */
    NSString* heading = ASTR(@"Ready for a call");
    NSString* subtitle = snapshot.config.live_translation ? ASTR(@"Live transcript active")
                        : snapshot.config.auto_trigger_mic ? ASTR(@"Automatic monitoring is on") : ASTR(@"Start manually");
    NSColor* dotColor = [NSColor colorWithSRGBRed:46.0/255.0 green:125.0/255.0 blue:79.0/255.0 alpha:1.0];

    if (permissionMissing && !recording && !paused && !pending) {
        heading = ASTR(@"Setup incomplete");
        if (!audioCaptureGranted && micGranted) {
            subtitle = ASTR(@"Records only the microphone");
        } else if (!micGranted && audioCaptureGranted) {
            subtitle = ASTR(@"Microphone required to record");
        } else {
            subtitle = ASTR(@"Microphone and system audio are missing.");
        }
        dotColor = [NSColor colorWithSRGBRed:178.0/255.0 green:106.0/255.0 blue:0.0/255.0 alpha:1.0];
    }

    if (paused && !recording) {
        heading = ASTR(@"Paused");
        subtitle = ASTR(@"Start manually");
        dotColor = [NSColor colorWithSRGBRed:178.0/255.0 green:106.0/255.0 blue:0.0/255.0 alpha:1.0];
    }

    if (recording) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double elapsed = snapshot.session_start_s > 0
            ? MAX(0.0, (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot.session_start_s) : 0;
        unsigned long seconds = (unsigned long)elapsed;
        NSString* time = [NSString stringWithFormat:@"%02lu:%02lu", seconds / 60, seconds % 60];
        heading = [NSString stringWithFormat:ASTR(@"In call · %@"), time];
        NSString* callTitle = snapshot.call_meta.calendar_title[0] ? menu_text(snapshot.call_meta.calendar_title)
                             : snapshot.call_meta.window_title[0] ? menu_text(snapshot.call_meta.window_title) : nil;
        subtitle = callTitle.length ? callTitle : (snapshot.config.live_translation ? ASTR(@"Live transcript active") : @"");
        dotColor = [NSColor colorWithSRGBRed:179.0/255.0 green:38.0/255.0 blue:30.0/255.0 alpha:1.0];
        if (paused) {
            heading = [NSString stringWithFormat:@"%@ · %@", ASTR(@"Paused"), time];
            dotColor = [NSColor colorWithSRGBRed:178.0/255.0 green:106.0/255.0 blue:0.0/255.0 alpha:1.0];
        }
    }

    if (pending) {
        if (_recordingTransitionPending || st == ASCOLTO_STATE_STOPPING) {
            heading = st == ASCOLTO_STATE_STOPPING || recording ? @"Saving session…" : (deferred ? @"Starting recording…" : @"Starting transcription…");
            subtitle = @"Waiting for permission or audio device";
        } else {
            heading = @"Updating settings…";
        }
        dotColor = [NSColor colorWithSRGBRed:100.0/255.0 green:118.0/255.0 blue:109.0/255.0 alpha:1.0];
    }

    if (modelLoading) {
        heading = @"Starting transcription…";
        subtitle = selectedModel ? menu_text(selectedModel->message) : @"Loading the selected model…";
        dotColor = [NSColor colorWithSRGBRed:100.0/255.0 green:118.0/255.0 blue:109.0/255.0 alpha:1.0];
    } else if (modelChecking && st == ASCOLTO_STATE_IDLE) {
        heading = @"Checking selected model…";
        subtitle = @"Verifying downloaded files before transcription can start";
        dotColor = [NSColor colorWithSRGBRed:100.0/255.0 green:118.0/255.0 blue:109.0/255.0 alpha:1.0];
    }

    if (!deferred && localModels.error[0] && !pending && !modelChecking) {
        heading = @"Local transcription needs attention";
        subtitle = menu_text(localModels.error);
        dotColor = [NSColor colorWithSRGBRed:178.0/255.0 green:106.0/255.0 blue:0.0/255.0 alpha:1.0];
    }
    if (snapshot.settings_error && !pending) {
        heading = @"Settings could not be saved";
        subtitle = @"Previous settings kept. Review database permissions.";
        dotColor = [NSColor colorWithSRGBRed:178.0/255.0 green:106.0/255.0 blue:0.0/255.0 alpha:1.0];
    }
    if (snapshot.storage_error && !pending) {
        heading = deferred ? @"Recording storage failed" : @"Transcript storage failed";
        subtitle = @"Local files retained. Review storage before starting another call.";
        dotColor = [NSColor colorWithSRGBRed:178.0/255.0 green:106.0/255.0 blue:0.0/255.0 alpha:1.0];
    }

    NSMenuItem* header = [[NSMenuItem alloc] initWithTitle:heading action:nil keyEquivalent:@""];
    AscoltoFillView* headerView = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 280, 50)];
    headerView.wantsLayer = YES;
    headerView.topLeftOrigin = YES;
    headerView.fillColor = NSColor.clearColor;
    AscoltoStatusDotView* dot = [[AscoltoStatusDotView alloc] initWithFrame:NSMakeRect(14, 17, 10, 10)];
    dot.dotColor = dotColor;
    [headerView addSubview:dot];

    NSTextField* title = [NSTextField labelWithString:heading];
    title.font = [NSFont systemFontOfSize:14.5 weight:NSFontWeightSemibold];
    title.textColor = AscoltoTheme.ink;
    title.frame = NSMakeRect(34, 13, 236, 18);
    [headerView addSubview:title];

    NSTextField* caption = [NSTextField labelWithString:subtitle];
    caption.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    caption.textColor = AscoltoTheme.muted;
    caption.lineBreakMode = NSLineBreakByTruncatingTail;
    caption.frame = NSMakeRect(34, 31, 236, 16);
    caption.toolTip = subtitle;
    [headerView addSubview:caption];

    header.view = headerView;
    [_statusMenu addItem:header];

    /* Missing required permission is the highlighted entry */
    if (permissionMissing && !recording && !paused && !pending) {
        NSString* permTitle = nil;
        SEL permAction = NULL;
        if (!micGranted) {
            permTitle = ASTR(@"Allow microphone…");
            permAction = @selector(onMicrophonePrivacy:);
        } else {
            permTitle = ASTR(@"Allow system audio…");
            permAction = @selector(onRequestSysAudioPermission:);
        }
        NSMenuItem* permItem = [[NSMenuItem alloc] initWithTitle:permTitle action:permAction keyEquivalent:@""];
        permItem.target = self;
        permItem.identifier = @"missingPermissionItem";

        AscoltoFillView* permView = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 280, 36)];
        permView.topLeftOrigin = YES;
        permView.fillColor = NSColor.clearColor;

        AscoltoFillView* pill = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(6, 2, 268, 32)];
        pill.topLeftOrigin = YES;
        pill.fillColor = [AscoltoTheme toneFill:AscoltoToneOptional];
        pill.cornerRadius = 8.0;
        [permView addSubview:pill];

        NSTextField* label = [NSTextField labelWithString:permTitle];
        label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        label.textColor = [AscoltoTheme toneInk:AscoltoToneOptional];
        label.frame = NSMakeRect(12, 7, 244, 18);
        [pill addSubview:label];

        NSButton* button = [NSButton buttonWithTitle:@"" target:self action:permAction];
        button.frame = NSMakeRect(6, 2, 268, 32);
        button.bordered = NO;
        button.transparent = YES;
        button.identifier = @"missingPermissionButton";
        button.toolTip = permTitle;
        button.accessibilityLabel = permTitle;
        NSAttributedString* attrTitle = [[NSAttributedString alloc] initWithString:permTitle attributes:@{
            NSForegroundColorAttributeName: [AscoltoTheme toneInk:AscoltoToneOptional],
            NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
        }];
        button.attributedTitle = attrTitle;
        [permView addSubview:button];
        permItem.view = permView;
        [_statusMenu addItem:permItem];
    }

    [_statusMenu addItem:[NSMenuItem separatorItem]];

    /* Recording controls */
    if (recording) {
        NSString* pauseTitle = paused ? ASTR(@"Continue") : ASTR(@"Pause");
        NSMenuItem* pauseItem = [self itemWithTitle:pauseTitle action:@selector(onTogglePause:) key:@""];
        [_statusMenu addItem:pauseItem];
        NSMenuItem* stopItem = [self itemWithTitle:ASTR(@"Stop recording") action:@selector(onStopRecording:) key:@"r"];
        stopItem.keyEquivalent = @"r";
        stopItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        stopItem.enabled = !_sessionTransitionPending;
        [_statusMenu addItem:stopItem];
        [_statusMenu addItem:[NSMenuItem separatorItem]];
    } else if (paused) {
        NSMenuItem* resumeItem = [self itemWithTitle:ASTR(@"Resume") action:@selector(onTogglePause:) key:@""];
        [_statusMenu addItem:resumeItem];
        NSMenuItem* stopItem = [self itemWithTitle:ASTR(@"Stop recording") action:@selector(onStopRecording:) key:@"r"];
        stopItem.keyEquivalent = @"r";
        stopItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        stopItem.enabled = !_sessionTransitionPending;
        [_statusMenu addItem:stopItem];
        [_statusMenu addItem:[NSMenuItem separatorItem]];
    } else if (st == ASCOLTO_STATE_STOPPING) {
        NSMenuItem* stopItem = [self itemWithTitle:@"Finishing session…" action:nil key:@"r"];
        stopItem.keyEquivalent = @"r";
        stopItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        stopItem.enabled = NO;
        [_statusMenu addItem:stopItem];
        [_statusMenu addItem:[NSMenuItem separatorItem]];
    } else {
        NSMenuItem* startItem = [self itemWithTitle:ASTR(@"Start recording") action:@selector(onToggleRecording:) key:@"r"];
        startItem.keyEquivalent = @"r";
        startItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        if (_sessionTransitionPending || modelLoading) startItem.title = @"Starting recording…";
        else if (modelChecking) startItem.title = @"Checking selected model…";
        startItem.enabled = !pending && !modelChecking;
        [_statusMenu addItem:startItem];
    }

    /* Live translation */
    NSMenuItem* liveItem = [self itemWithTitle:ASTR(@"Translate into Italian") action:@selector(onToggleLiveTranslation:) key:@"l"];
    liveItem.keyEquivalent = @"l";
    liveItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    liveItem.state = snapshot.config.live_translation ? NSControlStateValueOn : NSControlStateValueOff;
    [_statusMenu addItem:liveItem];
    /* The panel shows the live transcript whether or not translation is on. */
    NSMenuItem* panelItem = [self itemWithTitle:ASTR(@"Live transcript") action:@selector(onShowLivePanel:) key:@"l"];
    panelItem.keyEquivalent = @"l";
    panelItem.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
    [_statusMenu addItem:panelItem];

    [_statusMenu addItem:[NSMenuItem separatorItem]];

    /* Window */
    NSMenuItem* openItem = [self itemWithTitle:ASTR(@"Open Ascolto") action:@selector(onOpenApp:) key:@""];
    [_statusMenu addItem:openItem];

    /* Settings */
    NSMenuItem* settingsItem = [self itemWithTitle:ASTR(@"Settings…") action:@selector(onSettings:) key:@","];
    settingsItem.keyEquivalent = @",";
    settingsItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [_statusMenu addItem:settingsItem];

    [_statusMenu addItem:[NSMenuItem separatorItem]];

    /* Quit */
    NSMenuItem* quitItem = [self itemWithTitle:ASTR(@"Quit Ascolto") action:@selector(onQuit:) key:@"q"];
    quitItem.keyEquivalent = @"q";
    quitItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [_statusMenu addItem:quitItem];

    /* Settings window menus are not duplicated in the status menu. */
    NSMenu* langMenu = [[NSMenu alloc] initWithTitle:@"Lingua"];
    struct { const char* code; const char* label; } langs[] = {
        {"auto", "Detect automatically"}, {"it", "Italiano (it)"}, {"en", "English (en)"},
        {"de", "Deutsch (de)"}, {"fr", "Français (fr)"}, {"es", "Español (es)"},
        {"nl", "Nederlands (nl)"}, {"pl", "Polski (pl)"}
    };
    for (size_t i = 0; i < sizeof(langs)/sizeof(langs[0]); i++) {
        NSMenuItem* li = [self itemWithTitle:[NSString stringWithUTF8String:langs[i].label] action:@selector(onSelectLanguage:) key:@""];
        li.representedObject = [NSString stringWithUTF8String:langs[i].code];
        if (strcmp(snapshot.config.language, langs[i].code) == 0) li.state = NSControlStateValueOn;
        [langMenu addItem:li];
    }
    const ascolto_macos_device_info_t* devs = _deviceInventory.bytes;
    int n_devs = (int)(_deviceInventory.length / sizeof(*devs));
    NSMenu* micSub = [[NSMenu alloc] initWithTitle:@"Microfono"];
    NSMenuItem* defMicItem = [self itemWithTitle:@"System default" action:@selector(onSelectMicDevice:) key:@""];
    defMicItem.tag = 0;
    if (snapshot.config.mic_device_id == 0) defMicItem.state = NSControlStateValueOn;
    [micSub addItem:defMicItem];
    [micSub addItem:[NSMenuItem separatorItem]];
    for (int i = 0; i < n_devs; i++) {
        if (!devs[i].is_input) continue;
        NSMenuItem* di = [self itemWithTitle:[NSString stringWithUTF8String:devs[i].device_name] action:@selector(onSelectMicDevice:) key:@""];
        di.tag = (NSInteger)devs[i].device_id;
        if (snapshot.config.mic_device_id == devs[i].device_id) di.state = NSControlStateValueOn;
        [micSub addItem:di];
    }
    NSMenu* diarSub = [[NSMenu alloc] initWithTitle:@"Riconoscimento degli interlocutori"];
    struct { float val; const char* label; } presets[] = {
        {0.72f, "High sensitivity"}, {0.60f, "Balanced · recommended"}, {0.48f, "Conservative"}
    };
    for (size_t i = 0; i < 3; i++) {
        NSMenuItem* pi = [self itemWithTitle:[NSString stringWithUTF8String:presets[i].label] action:@selector(onSelectDiarizerThreshold:) key:@""];
        pi.representedObject = @(presets[i].val);
        if (fabsf(snapshot.config.diarizer_threshold - presets[i].val) < 0.04f) pi.state = NSControlStateValueOn;
        [diarSub addItem:pi];
    }
    _settingsMenus = @{@"languageMenu": langMenu, @"micMenu": micSub, @"speakersMenu": diarSub};
}

- (void)onActivity:(id)sender { (void)sender; [self prepareSettings]; [_settingsWindow showActivity]; }

- (void)prepareSettings {
    if (!_settingsWindow) {
        __weak AscoltoMenuController* weakSelf = self;
        _settingsWindow = [[AscoltoSettingsWindow alloc] initWithOptions:^NSDictionary* {
            AscoltoMenuController* owner = weakSelf;
            if (!owner) return @{};
            ascolto_live_snapshot_t snapshot;
            ascolto_live_app_read_snapshot(owner.app, &snapshot);
            NSMutableDictionary* values = [owner.settingsMenus mutableCopy];
            values[@"localModelAction"] = ^(NSString* action, NSString* model) {
                [owner performSessionAction:^(ascolto_live_app_t* app) {
                    /* Cancel was falling through to download, starting a second
                       transfer instead of stopping the first. */
                    if ([action isEqual:@"use"]) ascolto_local_models_select(app->local_models, model.UTF8String);
                    else if ([action isEqual:@"remove"]) ascolto_local_models_remove(app->local_models, model.UTF8String);
                    else if ([action isEqual:@"cancel"]) ascolto_local_models_cancel(app->local_models, model.UTF8String);
                    else if ([action isEqual:@"download"]) ascolto_local_models_download(app->local_models, model.UTF8String);
                }];
            };
            values[@"localModels"] = [NSValue valueWithPointer:owner.app->local_models];
            values[@"config"] = menu_text(snapshot.config.config_path);
            values[@"output"] = menu_text(snapshot.config.output_dir);
            values[@"automatic"] = @(snapshot.config.auto_trigger_mic);
            values[@"saveAudio"] = @(snapshot.config.save_audio);
            values[@"liveCorrection"] = @(snapshot.config.live_correction);
            values[@"currentCallImages"] = owner.imageCapture.currentCallOptions;
            values[@"imageScreenshots"] = @(snapshot.config.image_screenshots);
            values[@"imageClipboard"] = @(snapshot.config.image_clipboard);
            values[@"imageNotifications"] = @(snapshot.config.image_notifications);
            values[@"cloudRecap"] = @(snapshot.config.cloud_recap);
            values[@"tts"] = @(snapshot.config.recap_tts);
            values[@"busy"] = @(owner.sessionTransitionPending || owner.terminationPending);
            /* The local transcription queue loses its menu entry: Settings >
               Advanced > Activity keeps its state and recovery actions. */
            values[@"localQueue"] = ^NSDictionary* {
                AscoltoMenuController* current = weakSelf;
                if (!current || !current.app->deferred_worker) return @{};
                ascolto_deferred_snapshot_t queue = {0};
                ascolto_deferred_snapshot(current.app->deferred_worker, &queue);
                if (!queue.available) return @{};
                return @{@"processing": @(queue.processing), @"queued": @(queue.queued_count),
                    @"failed": @(queue.failed_count), @"model": @(queue.model_id), @"error": @(queue.error_code),
                    @"cancel": @(queue.cancel_job_id), @"retry": @(queue.retry_job_id),
                    @"progress": @(queue.total_frames > 0 ? 100.0 * queue.processed_frames / queue.total_frames : 0)};
            };
            values[@"localQueueAction"] = ^(NSString* action, NSNumber* job) {
                AscoltoMenuController* current = weakSelf;
                if (!current || !current.app->deferred_worker) return;
                if ([action isEqual:@"cancel"]) ascolto_deferred_request_cancel(current.app->deferred_worker, job.longLongValue);
                else ascolto_deferred_request_retry(current.app->deferred_worker, job.longLongValue);
                [current rebuildMenu];
            };
            values[@"microphonePermission"] = @(snapshot.microphone_permission);
            values[@"audioCapturePermission"] = @(snapshot.audio_capture_permission);
            values[@"audioCapturePermissionChecking"] = @(owner.systemAudioRequestPending);
            values[@"accessibilityPermission"] = @(snapshot.accessibility_permission);
            values[@"calendarPermission"] = @(snapshot.calendar_permission);
            values[@"state"] = @(snapshot.state);
            /* The call list protects the call being recorded from deletion. */
            values[@"sessionID"] = @(snapshot.database_session);
            values[@"paused"] = @(snapshot.session_paused && snapshot.state == ASCOLTO_STATE_RECORDING);
            /* The Call list's recording card drives the same session actions. */
            values[@"togglePause"] = ^{
                AscoltoMenuController* current = weakSelf;
                if (current) [current onTogglePause:nil];
            };
            values[@"stopRecording"] = ^{
                AscoltoMenuController* current = weakSelf;
                if (current) [current onStopRecording:nil];
            };
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            double elapsed = snapshot.session_start_s > 0 && snapshot.state != ASCOLTO_STATE_IDLE
                ? MAX(0.0, (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot.session_start_s) : 0;
            values[@"elapsed"] = @((NSInteger)elapsed);
            NSString* callTitle = snapshot.call_meta.calendar_title[0] ? menu_text(snapshot.call_meta.calendar_title) : nil;
            if (!callTitle.length && snapshot.call_meta.window_title[0]) callTitle = menu_text(snapshot.call_meta.window_title);
            values[@"callTitle"] = callTitle ?: @"";
            values[@"liveEnabled"] = @(snapshot.config.live_translation);
            NSString *liveOriginal = nil, *liveTranslation = nil, *liveStatus = nil;
            ascolto_live_last_pair(owner.app, &liveOriginal, &liveTranslation, &liveStatus);
            values[@"livePhrase"] = liveOriginal ?: @"";
            values[@"liveTranslation"] = liveTranslation ?: @"";
            values[@"liveStatus"] = liveStatus ?: @"";
            /* The call detail of the running call reads the live transcript
               through the same copied state as the live panel. */
            ascolto_live_turns_t liveTurns = {0};
            ascolto_live_app_copy_live_state(owner.app, &liveTurns, NULL, 0, NULL, NULL);
            values[@"liveTurns"] = ascolto_live_turns_to_models(&liveTurns);
            values[@"aiLabel"] = @"";
            return values;
        } target:self];
    }
}

- (void)onShowOnboarding:(id)sender {
    (void)sender;
    [self showOnboarding];
}

- (void)showOnboarding {
    if (!self.onboarding) {
        self.onboarding = [[AscoltoOnboardingController alloc] init];
        __weak AscoltoMenuController* weakSelf = self;
        self.onboarding.snapshot = ^NSDictionary* {
            AscoltoMenuController* owner = weakSelf;
            if (!owner) return @{};
            ascolto_live_snapshot_t snapshot;
            ascolto_live_app_read_snapshot(owner.app, &snapshot);
            return @{@"microphonePermission": @(snapshot.microphone_permission),
                     @"audioCapturePermission": @(snapshot.audio_capture_permission),
                     @"accessibilityPermission": @(snapshot.accessibility_permission),
                     @"calendarPermission": @(snapshot.calendar_permission),
                     @"liveEnabled": @(snapshot.config.live_translation)};
        };
        self.onboarding.requestPermission = ^(NSString* kind) {
            AscoltoMenuController* owner = weakSelf;
            if (!owner) return;
            if ([kind isEqual:@"mic"]) [owner onMicrophonePrivacy:nil];
            else if ([kind isEqual:@"sys"]) [owner onRequestSysAudioPermission:nil];
            else if ([kind isEqual:@"ax"]) [owner onRequestAccessibility:nil];
            else if ([kind isEqual:@"calendar"]) [owner onRequestCalendar:nil];
        };
        self.onboarding.setLiveTranslation = ^(BOOL enabled) {
            AscoltoMenuController* owner = weakSelf;
            if (!owner) return;
            ascolto_live_snapshot_t snapshot;
            ascolto_live_app_read_snapshot(owner.app, &snapshot);
            if (snapshot.config.live_translation != enabled) [owner onToggleLiveTranslation:nil];
        };
        self.onboarding.openSettings = ^(NSString* section) {
            AscoltoMenuController* owner = weakSelf;
            if (!owner) return;
            [owner prepareSettings];
            [owner.settingsWindow showSection:section];
        };
        self.onboarding.finish = ^{
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"onboardingComplete"];
            [weakSelf rebuildMenu];
        };
    }
    [self.onboarding present];
}

- (void)onOpenApp:(id)sender {
    (void)sender;
    [self prepareSettings];
    [_settingsWindow showCalls];
}

- (void)onSettings:(id)sender {
    (void)sender; [self prepareSettings]; [_settingsWindow showSettings];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender hasVisibleWindows:(BOOL)visible {
    (void)sender; (void)visible;
    [self prepareSettings];
    [_settingsWindow presentWindow];
    return YES;
}

- (void)applicationDidBecomeActive:(NSNotification*)notification {
    (void)notification;
    if (NSApp.activationPolicy==NSApplicationActivationPolicyRegular) {
        BOOL applied=ascolto_apply_application_icon();
        ascolto_diagnostic("Application icon active applied=%d",applied);
    }
}

- (void)onSelectAIRecap:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) { ascolto_live_app_set_cloud_recap(app, false); }];
}

- (void)showLivePanel {
    if (!self.livePanel) {
        self.livePanel = [[AscoltoLivePanel alloc] initWithApp:_app];
        __weak AscoltoMenuController* weakSelf = self;
        self.livePanel.openLiveSettings = ^{
            AscoltoMenuController* owner = weakSelf;
            if (!owner) return;
            [owner prepareSettings];
            [owner.settingsWindow showSection:@"Live translation"];
        };
        self.livePanel.togglePause = ^{
            AscoltoMenuController* owner = weakSelf;
            if (owner) [owner onTogglePause:nil];
        };
        self.livePanel.stopRecording = ^{
            AscoltoMenuController* owner = weakSelf;
            if (owner) [owner onStopRecording:nil];
        };
    }
    [self.livePanel show];
}

- (void)onShowLivePanel:(id)sender {
    (void)sender;
    [self showLivePanel];
}

- (void)onToggleLiveTranslation:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    BOOL enable = !snapshot.config.live_translation;
    /* The panel is the live transcript: turning translation off keeps it, it
       simply stops translating. */
    [self showLivePanel];
    __weak AscoltoMenuController* weakSelf = self;
    dispatch_async(_sessionQueue, ^{
        ascolto_live_app_set_live_translation(_app, enable);
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoMenuController* strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf rebuildMenu];
            if (enable) [strongSelf showLivePanel];
        });
    });
}

- (void)onMicrophonePrivacy:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    switch (snapshot.microphone_permission) {
        case ASCOLTO_PERMISSION_NOT_DETERMINED:
            ascolto_macos_request_microphone_permission();
            break;
        case ASCOLTO_PERMISSION_DENIED:
        case ASCOLTO_PERMISSION_RESTRICTED:
            [self openPrivacyPane:@"Privacy_Microphone"];
            break;
        default:
            break;
    }
}

- (void)onRunRecap:(id)sender {
    [self onSettings:sender]; [self.settingsWindow performAITask:@"recap"];
}

- (void)performSessionAction:(void (^)(ascolto_live_app_t*))action {
    if (_sessionTransitionPending || _terminationPending) return;
    _sessionTransitionPending = YES;
    _sessionActionStarted = CFAbsoluteTimeGetCurrent();
    _lastPendingLog = _sessionActionStarted;
    ascolto_diagnostic("UI session action queued");
    [self updateStatusBarTitle];
    dispatch_async(_sessionQueue, ^{
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        ascolto_diagnostic("UI session action begin");
        action(self.app);
        ascolto_diagnostic("UI session action end duration_ms=%.0f",
                          (CFAbsoluteTimeGetCurrent() - started) * 1000.0);
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
            self.sessionTransitionPending = NO;
            self.recordingTransitionPending = NO;
            [self updateStatusBarTitle];
            ascolto_diagnostic("UI session action presented");
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    });
}

- (void)onToggleRecording:(id)sender {
    (void)sender;
    if (_sessionTransitionPending || _terminationPending) return;
    _recordingTransitionPending = YES;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        if (snapshot.state == ASCOLTO_STATE_RECORDING || snapshot.state == ASCOLTO_STATE_STOPPING) {
            ascolto_live_app_stop_session(app);
        } else {
            ascolto_live_app_start_session(app, true);
        }
    }];
}

/* The live panel's stop button always ends the current session; it never
   starts one, so a second click on Termina? cannot open a new call. */
- (void)onStopRecording:(id)sender {
    (void)sender;
    if (_sessionTransitionPending || _terminationPending) return;
    _recordingTransitionPending = YES;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_app_stop_session(app);
    }];
}

- (void)onCancelLocalTranscription:(NSMenuItem*)sender {
    if (_terminationPending) return;
    ascolto_deferred_request_cancel(_app->deferred_worker, [sender.representedObject longLongValue]);
    [self rebuildMenu];
}

- (void)onRetryLocalTranscription:(NSMenuItem*)sender {
    if (_terminationPending) return;
    ascolto_deferred_request_retry(_app->deferred_worker, [sender.representedObject longLongValue]);
    [self rebuildMenu];
}

- (void)onToggleAutoTrigger:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_auto_trigger(app, !snapshot.config.auto_trigger_mic);
    }];
}

- (void)onTogglePause:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_paused(app, !snapshot.session_paused);
    }];
}

- (void)onToggleSaveAudio:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_save_audio(app, !snapshot.config.save_audio);
    }];
}

- (void)toggleImageOption:(ascolto_image_option_t)option {
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        bool current = option == ASCOLTO_IMAGE_SCREENSHOTS ? snapshot.config.image_screenshots
            : option == ASCOLTO_IMAGE_CLIPBOARD ? snapshot.config.image_clipboard : snapshot.config.image_notifications;
        ascolto_live_app_set_image_option(app, option, !current);
    }];
}
- (void)onToggleImageScreenshots:(id)sender { (void)sender; [self toggleImageOption:ASCOLTO_IMAGE_SCREENSHOTS]; }
- (void)onToggleImageClipboard:(id)sender { (void)sender; [self toggleImageOption:ASCOLTO_IMAGE_CLIPBOARD]; }
- (void)onToggleImageNotifications:(id)sender { (void)sender; [self toggleImageOption:ASCOLTO_IMAGE_NOTIFICATIONS]; }

- (void)onToggleLiveCorrection:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        /* The saved value applies from the next session; the running one keeps
           the refinement choice it started with. */
        ascolto_live_app_set_live_correction(app, !snapshot.config.live_correction);
    }];
}

- (void)onToggleCloudRecap:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_cloud_recap(app, !snapshot.config.cloud_recap);
    }];
}

- (void)onToggleRecapTTS:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_recap_tts(app, !snapshot.config.recap_tts);
    }];
}

- (void)onRunLegacyRecap:(id)sender {
    (void)sender;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        if (ascolto_recap_start(&snapshot.config, snapshot.current_md_path, false, false)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert* alert = [NSAlert new];
                alert.messageText = @"Could not generate the recap";
                alert.informativeText = @"Wait for audio saving to finish and check the Python setup described in README.macos.md.";
                [alert addButtonWithTitle:@"Close"];
                [alert runModal];
            });
        }
    }];
}

- (void)onSelectLanguage:(NSMenuItem*)sender {
    NSString* code = sender.representedObject;
    if (code) [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_app_set_language(app, code.UTF8String);
    }];
}

- (void)onSelectMicDevice:(NSMenuItem*)sender {
    uint32_t mic_id = (uint32_t)sender.tag;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_devices(app, mic_id, 0);
    }];
}

- (void)onSelectDiarizerThreshold:(NSMenuItem*)sender {
    NSNumber* number = sender.representedObject;
    if (number) [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_app_set_diarizer_threshold(app, number.floatValue);
    }];
}

- (void)onOpenLastTranscript:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    if (snapshot.current_md_path[0]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:snapshot.current_md_path]]];
    } else {
        [self onOpenOutputFolder:nil];
    }
}

- (void)onOpenOutputFolder:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:snapshot.config.output_dir]]];
}

- (void)onChangeOutputFolder:(id)sender {
    (void)sender;
    NSOpenPanel* panel=[NSOpenPanel openPanel];
    panel.canChooseDirectories=YES;panel.canChooseFiles=NO;panel.canCreateDirectories=YES;
    panel.message=@"Choose where new calls are saved. Existing calls keep their current paths.";
    [panel beginWithCompletionHandler:^(NSModalResponse result){
        if(result!=NSModalResponseOK)return;
        NSString* path=panel.URL.path;
        [self performSessionAction:^(ascolto_live_app_t* app){
            if(ascolto_live_app_set_output_directory(app,path.fileSystemRepresentation))
                dispatch_async(dispatch_get_main_queue(), ^{NSAlert* alert=[NSAlert new];alert.messageText=@"Could not save the archive folder";alert.informativeText=@"Check the folder path and write permissions.";[alert runModal];});
        }];
    }];
}

- (void)onEditKeywords:(id)sender {
    [self onSettings:sender];
    [self.settingsWindow setValue:@"Transcription" forKey:@"category"];
    [self.settingsWindow performSelector:@selector(buildPage)];
}

- (void)onRequestSysAudioPermission:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    if (snapshot.audio_capture_permission == ASCOLTO_PERMISSION_GRANTED || self.systemAudioRequestPending) return;
    /* Settings shows a spinner until the request lands somewhere visible. */
    self.systemAudioRequestPending = YES;
    [_settingsWindow refreshNativeValues];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        bool started = ascolto_macos_request_audio_capture_permission();
        ascolto_diagnostic("Call audio permission request started=%d", started);
        /* A denied or already granted tap starts silently and macOS shows no
           prompt, so the button must still lead somewhere: System Settings
           shows the real switch. The delay leaves room for a first prompt. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((started ? 1.5 : 0) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.systemAudioRequestPending = NO;
            [self->_settingsWindow refreshNativeValues];
            if (ascolto_macos_audio_capture_permission_state() == ASCOLTO_PERMISSION_GRANTED) return;
            [self openPrivacyPane:@"Privacy_ScreenCapture"];
        });
    });
}

- (void)onRequestAccessibility:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    if (snapshot.accessibility_permission == ASCOLTO_PERMISSION_GRANTED) return;
    ascolto_macos_request_accessibility_permission();
}

- (void)onRequestCalendar:(id)sender {
    (void)sender;
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    switch (snapshot.calendar_permission) {
        case ASCOLTO_PERMISSION_NOT_DETERMINED:
            ascolto_macos_request_calendar_permission();
            break;
        case ASCOLTO_PERMISSION_DENIED:
        case ASCOLTO_PERMISSION_RESTRICTED:
            [self openPrivacyPane:@"Privacy_Calendars"];
            break;
        default:
            break;
    }
}

- (void)showQuitConfirmation {
    if (!_quitConfirmPanel) {
        AscoltoQuitConfirmPanel* panel = [[AscoltoQuitConfirmPanel alloc] initWithContentRect:NSMakeRect(0, 0, 380, 180)
                                                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView
                                                                                      backing:NSBackingStoreBuffered
                                                                                        defer:NO];
        panel.titleVisibility = NSWindowTitleHidden;
        panel.titlebarAppearsTransparent = YES;
        panel.backgroundColor = NSColor.clearColor;
        panel.opaque = NO;
        panel.hasShadow = YES;
        panel.identifier = @"quitConfirmPanel";
        panel.quitTarget = self;
        _quitConfirmPanel = panel;
    }

    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);

    AscoltoFillView* content = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 380, 180)];
    content.fillColor = AscoltoTheme.card;
    content.borderColor = AscoltoTheme.rule;
    content.borderWidth = 1.0;
    content.cornerRadius = 16.0;
    content.topLeftOrigin = YES;
    _quitConfirmPanel.contentView = content;

    NSTextField* title = [NSTextField labelWithString:ASTR(@"You are recording. End and quit?")];
    title.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    title.textColor = AscoltoTheme.ink;
    title.frame = NSMakeRect(24, 24, 332, 22);
    title.identifier = @"quitConfirmTitle";
    [content addSubview:title];

    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    double elapsed = snapshot.session_start_s > 0 && snapshot.state != ASCOLTO_STATE_IDLE
        ? MAX(0.0, (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot.session_start_s) : 0;
    unsigned long seconds = (unsigned long)elapsed;
    NSString* timeStr = [NSString stringWithFormat:@"%02lu:%02lu", seconds / 60, seconds % 60];
    NSString* callTitle = snapshot.call_meta.calendar_title[0] ? menu_text(snapshot.call_meta.calendar_title)
                         : snapshot.call_meta.window_title[0] ? menu_text(snapshot.call_meta.window_title) : nil;
    NSString* line1 = callTitle.length ? [NSString stringWithFormat:@"«%@» · %@", callTitle, timeStr] : timeStr;
    NSString* line2 = ASTR(@"Audio is saved before closing.");
    NSString* infoText = [NSString stringWithFormat:@"%@\n%@", line1, line2];

    NSTextField* info = [NSTextField wrappingLabelWithString:infoText];
    info.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
    info.textColor = AscoltoTheme.muted;
    info.frame = NSMakeRect(24, 56, 332, 44);
    info.identifier = @"quitConfirmInfo";
    [content addSubview:info];

    AscoltoButton* endBtn = [AscoltoButton title:ASTR(@"End and quit") style:AscoltoButtonStyleDestructive target:self action:@selector(confirmQuitAction:)];
    endBtn.frame = NSMakeRect(104, 120, 152, 36);
    endBtn.identifier = @"confirmQuit";
    endBtn.accessibilityLabel = ASTR(@"End and quit");
    [content addSubview:endBtn];

    AscoltoButton* cancelBtn = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePrimary target:self action:@selector(cancelQuitAction:)];
    cancelBtn.frame = NSMakeRect(264, 120, 92, 36);
    cancelBtn.identifier = @"cancelQuit";
    cancelBtn.accessibilityLabel = ASTR(@"Cancel");
    cancelBtn.keyEquivalent = @"\r";
    [content addSubview:cancelBtn];

    _quitConfirmationActive = YES;
    [_quitConfirmPanel center];
    [_quitConfirmPanel makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)confirmQuitAction:(id)sender {
    (void)sender;
    _quitConfirmationActive = NO;
    [_quitConfirmPanel orderOut:nil];
    _terminationConfirmed = YES;
    if (_requestTermination) _requestTermination();
    else [NSApp terminate:nil];
}

- (void)cancelQuitAction:(id)sender {
    (void)sender;
    _quitConfirmationActive = NO;
    [_quitConfirmPanel orderOut:nil];
}

- (void)onQuit:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    if (_terminationPending) return NSTerminateLater;

    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    BOOL isRecording = (snapshot.state == ASCOLTO_STATE_RECORDING || snapshot.state == ASCOLTO_STATE_PAUSED);
    if (isRecording && !_terminationConfirmed && !getenv("ASCOLTO_MENUBAR_SMOKE_MS")) {
        /* Cancel this request while asking: the app keeps running normally, and
           confirming asks to terminate again. */
        [self showQuitConfirmation];
        return NSTerminateCancel;
    }

    [_settingsWindow cancelWorker];
    [_settingsWindow stopActivityRefresh];
    _terminationPending = YES;
    [_refreshTimer invalidate];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      ascolto_control_stop(self.control);
      self.control = NULL;
      dispatch_async(self.sessionQueue, ^{
        if (self.capture && *self.capture) {
            ascolto_macos_capture_stop(*self.capture);
            *self.capture = NULL;
        }
        ascolto_live_app_stop_session(self.app);
        ascolto_deferred_shutdown(self.app->deferred_worker);
        ascolto_archive_wait();
        /* NSTerminateLater may run a nested modal loop inside a main dispatch
           callback. Schedule its reply on the run loop so that callback can finish. */
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
            if (getenv("ASCOLTO_CAPTURE_SMOKE_TEST")) {
                fflush(NULL);
                exit(self.captureSmokeFailed ? 1 : 0);
            }
            [sender replyToApplicationShouldTerminate:YES];
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
      });
    });
    return NSTerminateLater;
}

@end

int ascolto_run_menubar_app(ascolto_live_app_t* app, ascolto_macos_capture_t** capture) {
    if (!app) return -1;
    @autoreleasepool {
        NSApplication* nsApp = [NSApplication sharedApplication];
        NSString* uiLanguage = [NSUserDefaults.standardUserDefaults stringForKey:@"uiLanguage"];
        if (uiLanguage.length) AscoltoSetUILanguagePreference(uiLanguage);
        [nsApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        BOOL iconApplied=ascolto_apply_application_icon();
        ascolto_diagnostic("Application icon startup applied=%d",iconApplied);
        NSMenu* mainMenu=[[NSMenu alloc] initWithTitle:@"Ascolto"];
        NSMenuItem* applicationItem=[[NSMenuItem alloc] initWithTitle:@"Ascolto" action:nil keyEquivalent:@""];
        NSMenu* applicationMenu=[[NSMenu alloc] initWithTitle:@"Ascolto"];
        [applicationMenu addItemWithTitle:@"Hide Ascolto" action:@selector(hide:) keyEquivalent:@"h"];
        NSMenuItem* hideOthers=[applicationMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
        hideOthers.keyEquivalentModifierMask=NSEventModifierFlagCommand|NSEventModifierFlagOption;
        [applicationMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
        [applicationMenu addItem:NSMenuItem.separatorItem];
        [applicationMenu addItemWithTitle:@"Quit Ascolto" action:@selector(terminate:) keyEquivalent:@"q"];
        applicationItem.submenu=applicationMenu; [mainMenu addItem:applicationItem];
        /* Text fields get Command-X/C/V/A/Z only through these items: without an
           Edit menu an API key cannot be pasted with the keyboard. */
        NSMenuItem* editItem=[[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
        NSMenu* editMenu=[[NSMenu alloc] initWithTitle:@"Edit"];
        [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
        NSMenuItem* redo=[editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
        redo.keyEquivalentModifierMask=NSEventModifierFlagCommand|NSEventModifierFlagShift;
        [editMenu addItem:NSMenuItem.separatorItem];
        [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
        [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
        [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
        [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
        editItem.submenu=editMenu; [mainMenu addItem:editItem];
        NSMenuItem* windowItem=[[NSMenuItem alloc] initWithTitle:@"Window" action:nil keyEquivalent:@""];
        NSMenu* windowMenu=[[NSMenu alloc] initWithTitle:@"Window"];
        [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
        [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
        NSMenuItem* fullScreen=[windowMenu addItemWithTitle:@"Toggle Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
        fullScreen.keyEquivalentModifierMask=NSEventModifierFlagCommand|NSEventModifierFlagControl;
        [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        windowItem.submenu=windowMenu; [mainMenu addItem:windowItem];
        nsApp.mainMenu=mainMenu; nsApp.windowsMenu=windowMenu;

        /* The tap gives silence, not an error, when access is missing, so the
           grant is known only once audio arrives. Remember it across launches. */
        ascolto_macos_remember_audio_capture_permission(
            [NSUserDefaults.standardUserDefaults boolForKey:@"systemAudioHeard"]);
        AscoltoMenuController* controller = [[AscoltoMenuController alloc] initWithApp:app];
        nsApp.delegate = controller;
        controller.capture = capture;
        if (![NSUserDefaults.standardUserDefaults boolForKey:@"onboardingComplete"] && !getenv("ASCOLTO_SKIP_ONBOARDING")) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [controller showOnboarding];
            });
        }
        const char* openSection = getenv("ASCOLTO_OPEN_SECTION");
        if (openSection && *openSection) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [controller prepareSettings];
                [controller.settingsWindow showSection:[NSString stringWithUTF8String:openSection]];
            });
        }
        /* Finalize on the main queue; mutexes and ffmpeg are unsafe in POSIX signal handlers. */
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t term_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_t int_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(term_source, ^{ [nsApp terminate:nil]; });
        dispatch_source_set_event_handler(int_source, ^{ [nsApp terminate:nil]; });
        dispatch_resume(term_source);
        dispatch_resume(int_source);

        if (getenv("ASCOLTO_CAPTURE_SMOKE_TEST")) {
            /* Drive the same menu action that the user clicked and check the real MIC.
               Use temporary artifacts; a parent runner bounds hardware API waits. */
            const char* rounds_env = getenv("ASCOLTO_CAPTURE_TEST_ROUNDS");
            int rounds = rounds_env ? atoi(rounds_env) : 1;
            if (rounds < 1 || rounds > 3) rounds = 1;
            for (int round = 0; round < rounds; round++) {
                __block int starting_ticks = 0;
                int offset = round * 7;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((offset + 0.25) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    starting_ticks = controller.smokeMainThreadTicks;
                    if (getenv("ASCOLTO_DEVICE_TEST_DELAY_MS")) {
                        double menu_start = CFAbsoluteTimeGetCurrent();
                        [controller menuWillOpen:controller.statusMenu];
                        double menu_ms = (CFAbsoluteTimeGetCurrent() - menu_start) * 1000.0;
                        BOOL passed = menu_ms < 100.0 && controller.deviceRefreshPending;
                        if (!passed) controller.captureSmokeFailed = YES;
                        printf("[capture-smoke] Menu during slow inventory: %s | duration_ms=%.2f\n", passed ? "PASS" : "FAIL", menu_ms);
                    }
                    [controller onToggleRecording:nil];
                    if (getenv("ASCOLTO_DEVICE_TEST_DELAY_MS")) {
                        /* Simulate menu tracking while the initiating main-dispatch
                           callback is still active. Its completion must run here. */
                        CFRunLoopRunInMode((__bridge CFStringRef)NSEventTrackingRunLoopMode, 0.5, false);
                        BOOL passed = !controller.sessionTransitionPending;
                        if (!passed) controller.captureSmokeFailed = YES;
                        printf("[capture-smoke] Start completion during menu tracking: %s\n", passed ? "PASS" : "FAIL");
                    }
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (offset + 4) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    ascolto_live_snapshot_t snapshot;
                    ascolto_live_app_read_snapshot(app, &snapshot);
                    long long mic_samples = snapshot.mic_samples;
                    long long mic_padding = snapshot.mic_padding;
                    const char* delay_env = getenv("ASCOLTO_CAPTURE_TEST_START_DELAY_MS");
                    BOOL delayed_start = delay_env && atoi(delay_env) >= 4000;
                    BOOL pending_permission = getenv("ASCOLTO_CAPTURE_TEST_PERMISSION_DELAY_MS") != NULL;
                    BOOL passed = controller.smokeMainThreadTicks - starting_ticks >= 4 &&
                                  !controller.sessionTransitionPending &&
                                  (delayed_start || pending_permission || mic_samples - mic_padding >= ASCOLTO_SAMPLE_RATE);
                    if (!passed) controller.captureSmokeFailed = YES;
                    printf("[capture-smoke] Start: %s | main_ticks=%d | MIC samples=%lld | MIC padding=%lld\n",
                           passed ? "PASS" : "FAIL", controller.smokeMainThreadTicks, mic_samples, mic_padding);
                    double action_start = CFAbsoluteTimeGetCurrent();
                    [controller onToggleRecording:nil];
                    double action_ms = (CFAbsoluteTimeGetCurrent() - action_start) * 1000.0;
                    if (action_ms > 100.0) controller.captureSmokeFailed = YES;
                    printf("[capture-smoke] Stop action returned in %.2f ms\n", action_ms);
                    if (pending_permission) {
                        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
                        ascolto_live_app_read_snapshot(app, &snapshot);
                        BOOL cancelled = snapshot.state == ASCOLTO_STATE_IDLE &&
                                         !controller.sessionTransitionPending && snapshot.mic_samples == 0;
                        if (!cancelled) controller.captureSmokeFailed = YES;
                        printf("[capture-smoke] Stop during pending permission: %s\n", cancelled ? "PASS" : "FAIL");
                    }
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((offset + 6.75) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    ascolto_live_snapshot_t snapshot;
                    ascolto_live_app_read_snapshot(app, &snapshot);
                    BOOL stopped = snapshot.state == ASCOLTO_STATE_IDLE;
                    BOOL passed = stopped && !controller.sessionTransitionPending;
                    if (!passed) controller.captureSmokeFailed = YES;
                    printf("[capture-smoke] Stop: %s | main_ticks=%d\n", passed ? "PASS" : "FAIL", controller.smokeMainThreadTicks);
                    if (getenv("ASCOLTO_DEVICE_TEST_DELAY_MS")) {
                        BOOL cache_ready = controller.deviceInventory.length > 0;
                        if (!cache_ready) controller.captureSmokeFailed = YES;
                        printf("[capture-smoke] Device cache populated: %s\n", cache_ready ? "PASS" : "FAIL");
                    }
                    fflush(NULL);
                });
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, rounds * 7 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                [nsApp terminate:nil];
            });
        }

        /* Drive the same permission actions the user clicks. The companion
           script checks tccd logs for the resulting TCC requests. */
        if (getenv("ASCOLTO_PERMISSION_SMOKE_TEST")) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                printf("[permission-smoke] bundle=%s\n", NSBundle.mainBundle.bundlePath.UTF8String);
                printf("[permission-smoke] microphone action\n");
                fflush(NULL);
                [controller onMicrophonePrivacy:nil];
                printf("[permission-smoke] call audio action\n");
                fflush(NULL);
                [controller onRequestSysAudioPermission:nil];
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ascolto_live_snapshot_t snapshot;
                ascolto_live_app_read_snapshot(app, &snapshot);
                printf("[permission-smoke] microphone-state=%s audio-state=%s snapshot-microphone=%s snapshot-audio=%s\n",
                       permission_state_name(ascolto_macos_microphone_permission_state()),
                       permission_state_name(ascolto_macos_audio_capture_permission_state()),
                       permission_state_name(snapshot.microphone_permission),
                       permission_state_name(snapshot.audio_capture_permission));
                fflush(NULL);
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                printf("[permission-smoke] done\n");
                fflush(NULL);
                [nsApp terminate:nil];
            });
        }

        /* Support automated smoke-test exit via environment variable ASCOLTO_MENUBAR_SMOKE_MS */
        const char* smoke_ms = getenv("ASCOLTO_MENUBAR_SMOKE_MS");
        if (smoke_ms && atoi(smoke_ms) > 0) {
            double delay_s = (double)atoi(smoke_ms) / 1000.0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay_s * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [controller rebuildMenu];
                [controller updateStatusBarTitle];
                [nsApp terminate:nil];
            });
        }

        [nsApp run];
        dispatch_source_cancel(term_source);
        dispatch_source_cancel(int_source);
    }
    return 0;
}
