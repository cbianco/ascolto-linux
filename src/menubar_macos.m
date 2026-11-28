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
#import "theme.h"
#import "strings.h"
#import "onboarding.h"
#include "ascolto/ai_settings.h"
#include "ascolto/deferred.h"

static NSString* menu_text(const char* text) {
    return text ? ([NSString stringWithUTF8String:text] ?: @"") : @"";
}


@interface AscoltoLiveTurn : NSObject
@property NSString* time;
@property NSString* speaker;
@property NSString* language;
@property NSString* original;
@property NSString* translation;
@end
@implementation AscoltoLiveTurn
@end

static NSArray<AscoltoLiveTurn*>* ascolto_parse_live_turns(NSString* text) {
    NSMutableArray<AscoltoLiveTurn*>* turns = [NSMutableArray array];
    for (NSString* block in [text ?: @"" componentsSeparatedByString:@"\n\n"]) {
        NSArray<NSString*>* lines = [block componentsSeparatedByString:@"\n"];
        if (!lines.count) continue;
        NSString* header = lines.firstObject;
        if (![header hasPrefix:@"["]) continue;
        AscoltoLiveTurn* turn = [AscoltoLiveTurn new];
        NSRange close = [header rangeOfString:@"]"];
        NSRange arrow = [header rangeOfString:@"→"];
        if (close.location != NSNotFound) {
            turn.time = [header substringWithRange:NSMakeRange(1, close.location - 1)];
            NSRange rest = NSMakeRange(close.location + 1, header.length - close.location - 1);
            if (arrow.location != NSNotFound && arrow.location > rest.location) {
                turn.speaker = [[header substringWithRange:rest] componentsSeparatedByString:@"·"].firstObject;
                turn.language = [[header substringFromIndex:arrow.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            } else {
                turn.speaker = [header substringWithRange:rest];
            }
            turn.speaker = [turn.speaker stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        NSMutableArray<NSString*>* body = [NSMutableArray array];
        for (NSUInteger index = 1; index < lines.count; index++) {
            NSString* line = lines[index];
            if ([line hasPrefix:@"→"]) {
                turn.translation = [[line substringFromIndex:1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            } else if (line.length) {
                [body addObject:line];
            }
        }
        turn.original = [body componentsJoinedByString:@" "];
        [turns addObject:turn];
    }
    return turns;
}

@interface AscoltoLivePanel : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSPanel* panel;
@property (nonatomic, strong) NSStackView* turns;
@property (nonatomic, strong) NSTextField* statusLabel;
@property (nonatomic, strong) NSTextField* footer;
@property (nonatomic, strong) NSView* statusDot;
@property (nonatomic, assign) ascolto_live_app_t* app;
@property (nonatomic, assign) NSInteger renderedTurns;
@property (nonatomic, assign) CGFloat textSize;
- (instancetype)initWithApp:(ascolto_live_app_t*)app;
- (void)show;
- (void)hide;
- (void)refresh;
@end

@implementation AscoltoLivePanel

- (instancetype)initWithApp:(ascolto_live_app_t*)app {
    self = [super init];
    if (!self) return nil;
    _app = app;
    NSInteger size = [NSUserDefaults.standardUserDefaults integerForKey:@"livePanelTextSize"];
    _textSize = size == 0 ? 12 : size == 2 ? 16 : 14;
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 560, 460)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                  NSWindowStyleMaskResizable | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.title = ASTR(@"Live translation");
    _panel.level = NSFloatingWindowLevel;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary;
    _panel.hidesOnDeactivate = NO;
    _panel.becomesKeyOnlyIfNeeded = YES;
    _panel.releasedWhenClosed = NO;
    _panel.delegate = self;
    _panel.sharingType = [NSUserDefaults.standardUserDefaults boolForKey:@"livePanelHideOnShare"] ? NSWindowSharingNone : NSWindowSharingReadOnly;

    NSView* content = _panel.contentView;
    content.wantsLayer = YES;

    NSTextField* title = [AscoltoTheme label:ASTR(@"Live translation") font:[AscoltoTheme semiboldFontOfSize:14] color:AscoltoTheme.ink];
    title.frame = NSMakeRect(20, 424, 240, 20);
    title.autoresizingMask = NSViewMaxYMargin;
    [content addSubview:title];
    NSTextField* subtitle = [AscoltoTheme label:@"Inglese → Italiano" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    subtitle.frame = NSMakeRect(20, 404, 240, 18);
    subtitle.autoresizingMask = NSViewMaxYMargin;
    [content addSubview:subtitle];

    AscoltoFillView* statusDot = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(20, 380, 8, 8)];
    statusDot.cornerRadius = 4;
    statusDot.fillColor = AscoltoTheme.muted;
    _statusDot = statusDot;
    [content addSubview:_statusDot];
    _statusLabel = [AscoltoTheme label:ASTR(@"Waiting") font:[AscoltoTheme mediumFontOfSize:11] color:AscoltoTheme.muted];
    _statusLabel.frame = NSMakeRect(34, 373, 300, 18);
    [content addSubview:_statusLabel];
    NSTextField* privacy = [AscoltoTheme label:ASTR(@"Not shared") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    privacy.alignment = NSTextAlignmentRight;
    privacy.frame = NSMakeRect(360, 373, 180, 18);
    privacy.autoresizingMask = NSViewMinXMargin;
    [content addSubview:privacy];

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 34, 560, 330)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSView* document = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 560, 330)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    _turns = [[NSStackView alloc] initWithFrame:NSZeroRect];
    _turns.orientation = NSUserInterfaceLayoutOrientationVertical;
    _turns.alignment = NSLayoutAttributeLeading;
    _turns.spacing = 14;
    _turns.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:_turns];
    [NSLayoutConstraint activateConstraints:@[
        [_turns.leadingAnchor constraintEqualToAnchor:document.leadingAnchor constant:20],
        [_turns.trailingAnchor constraintEqualToAnchor:document.trailingAnchor constant:-20],
        [_turns.topAnchor constraintEqualToAnchor:document.topAnchor constant:12],
        [_turns.bottomAnchor constraintEqualToAnchor:document.bottomAnchor constant:-12],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];
    scroll.documentView = document;
    [content addSubview:scroll];

    _footer = [AscoltoTheme label:@"—" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    _footer.frame = NSMakeRect(20, 8, 520, 18);
    _footer.autoresizingMask = NSViewWidthSizable;
    [content addSubview:_footer];
    return self;
}

- (void)show {
    [_panel orderFrontRegardless];
    [self refresh];
}

- (void)hide {
    [_panel orderOut:nil];
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
}

- (void)refresh {
    char text[16384] = {0};
    char status[128] = {0};
    bool active = false;
    ascolto_live_app_copy_live_state(_app, text, sizeof(text), status, sizeof(status), &active);
    NSString* statusText = status[0] ? [NSString stringWithUTF8String:status] : nil;
    _statusLabel.stringValue = statusText.length ? statusText : ASTR(@"Waiting");
    _statusLabel.textColor = active ? [AscoltoTheme toneInk:AscoltoToneSuccess] : AscoltoTheme.muted;
    ((AscoltoFillView*)_statusDot).fillColor = active ? [AscoltoTheme toneInk:AscoltoToneSuccess] : AscoltoTheme.muted;

    NSArray<AscoltoLiveTurn*>* turns = ascolto_parse_live_turns(text[0] ? [NSString stringWithUTF8String:text] : nil);
    _footer.stringValue = turns.count ? [NSString stringWithFormat:ASTR(@"Whole call · %d turns"), (int)turns.count] : ASTR(@"The call started, but nobody has spoken yet.");
    if ((NSInteger)turns.count == _renderedTurns) return;
    _renderedTurns = turns.count;
    for (NSView* view in _turns.arrangedSubviews.copy) {
        [_turns removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    if (!turns.count) {
        NSTextField* empty = [AscoltoTheme label:ASTR(@"The call started, but nobody has spoken yet.") font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted];
        [_turns addArrangedSubview:empty];
        [empty.widthAnchor constraintEqualToAnchor:_turns.widthAnchor].active = YES;
    }
    for (NSUInteger index = 0; index < turns.count; index++) {
        AscoltoLiveTurn* turn = turns[index];
        NSMutableArray<NSView*>* views = [NSMutableArray array];
        AscoltoStatusPill* chip = [AscoltoTheme statusPill:(turn.speaker.length ? turn.speaker.uppercaseString : [NSString stringWithFormat:ASTR(@"SPEAKER %d"), (int)(index + 1)]) tone:AscoltoToneNeutral];
        chip.label.font = [AscoltoTheme microFont];
        chip.cornerRadius = 10;
        [chip.heightAnchor constraintEqualToConstant:20].active = YES;
        [chip.widthAnchor constraintGreaterThanOrEqualToConstant:86].active = YES;
        NSTextField* time = [AscoltoTheme label:turn.time ?: @"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        NSStackView* header = [NSStackView stackViewWithViews:@[chip, time]];
        header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        header.spacing = 8;
        [views addObject:header];
        if (turn.original.length) {
            NSTextField* original = [AscoltoTheme label:turn.original font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
            [views addObject:original];
        }
        NSString* translated = turn.translation.length ? turn.translation : ASTR(@"Translation unavailable");
        NSTextField* translation = [AscoltoTheme label:translated font:[NSFont systemFontOfSize:_textSize weight:NSFontWeightMedium]
                                                  color:turn.translation.length ? AscoltoTheme.ink : AscoltoTheme.muted];
        [views addObject:translation];
        NSStackView* block = [NSStackView stackViewWithViews:views];
        block.orientation = NSUserInterfaceLayoutOrientationVertical;
        block.alignment = NSLayoutAttributeLeading;
        block.spacing = 4;
        [_turns addArrangedSubview:block];
        [block.widthAnchor constraintEqualToAnchor:_turns.widthAnchor].active = YES;
        if (index + 1 < turns.count) {
            NSView* rule = [AscoltoTheme ruleView];
            [rule.heightAnchor constraintEqualToConstant:1].active = YES;
            [_turns addArrangedSubview:rule];
            [rule.widthAnchor constraintEqualToAnchor:_turns.widthAnchor].active = YES;
        }
    }
    [_panel.contentView layoutSubtreeIfNeeded];
}

@end


static void ascolto_live_last_pair(ascolto_live_app_t* app, NSString** original, NSString** translation, NSString** status) {
    char text[16384] = {0};
    char state[128] = {0};
    bool active = false;
    ascolto_live_app_copy_live_state(app, text, sizeof(text), state, sizeof(state), &active);
    if (status) *status = state[0] ? [NSString stringWithUTF8String:state] : nil;
    AscoltoLiveTurn* last = ascolto_parse_live_turns(text[0] ? [NSString stringWithUTF8String:text] : nil).lastObject;
    if (original) *original = last.original;
    if (translation) *translation = last.translation;
}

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
@property (nonatomic, assign) CFAbsoluteTime lastDeviceRefresh;
@property (nonatomic, assign) CFAbsoluteTime sessionActionStarted;
@property (nonatomic, assign) CFAbsoluteTime lastPendingLog;
@property (nonatomic, assign) BOOL sessionTransitionPending;
@property (nonatomic, assign) BOOL recordingTransitionPending;
@property (nonatomic, assign) BOOL terminationPending;
@property (nonatomic, assign) int smokeMainThreadTicks;
@property (nonatomic, assign) BOOL captureSmokeFailed;
@property (nonatomic, strong) AscoltoSettingsWindow* settingsWindow;
@property (nonatomic, strong) AscoltoLivePanel* livePanel;
@property (nonatomic, strong) AscoltoOnboardingController* onboarding;
@property (nonatomic, strong) NSDictionary* settingsMenus;
@property (nonatomic, assign) BOOL statusMenuTracking;

@end

@implementation AscoltoMenuController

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
    if (!liveSnapshot.config.live_translation) [self.livePanel hide];
    else if (self.livePanel && self.livePanel.panel.isVisible) [self.livePanel refresh];
    if (_smokeMainThreadTicks == 1) {
        NSRect frame = _statusItem.button.window.frame;
        ascolto_diagnostic("Status item visible=%d image=%d frame=%.0f,%.0f,%.0f,%.0f",
                          _statusItem.isVisible, _statusItem.button.image != nil,
                          frame.origin.x, frame.origin.y, frame.size.width, frame.size.height);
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
    BOOL recording = !pending && snapshot.state == ASCOLTO_STATE_RECORDING;
    NSImage* icon = ascolto_status_icon(recording, snapshot.state == ASCOLTO_STATE_PAUSED, pending);
    _statusItem.button.image = icon;
    _statusItem.button.imagePosition = NSImageOnly;
    _statusItem.button.title = @"";
    _recordingBadge.hidden = !recording;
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
    _statusMenu.minimumWidth = 320;

    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);
    ascolto_local_models_snapshot_t localModels = {0};
    ascolto_local_models_snapshot(_app->local_models, &localModels);
    const ascolto_model_snapshot_t* selectedModel = NULL;
    for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; ++i)
        if (!strcmp(localModels.models[i].id, localModels.selected)) selectedModel = &localModels.models[i];
    ascolto_app_state_t st = snapshot.state;
    BOOL deferred = _app->deferred_worker != NULL;
    ascolto_deferred_snapshot_t queue = {0};
    ascolto_deferred_snapshot(_app->deferred_worker, &queue);
    BOOL modelLoading = !deferred && localModels.loading[0] != 0;
    BOOL modelChecking = !deferred && selectedModel && selectedModel->state == ASCOLTO_MODEL_CHECKING;
    BOOL pending = _sessionTransitionPending || st == ASCOLTO_STATE_STOPPING || modelLoading;
    BOOL recording = st == ASCOLTO_STATE_RECORDING;

    /* Header: state first, details second. */
    NSString* heading = ASTR(@"Ready for a call");
    NSString* subtitle = snapshot.config.live_translation ? ASTR(@"Live translation active")
                        : snapshot.config.auto_trigger_mic ? ASTR(@"Automatic monitoring is on") : ASTR(@"Start manually");
    if (st == ASCOLTO_STATE_PAUSED) {
        heading = ASTR(@"Pause") == nil ? @"Paused" : @"Paused";
        subtitle = ASTR(@"Start manually");
    }
    if (recording) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double elapsed = (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot.session_start_s;
        unsigned long seconds = (unsigned long)MAX(0.0, elapsed);
        heading = [NSString stringWithFormat:ASTR(@"In call · %@"), [NSString stringWithFormat:@"%02lu:%02lu", seconds / 60, seconds % 60]];
        NSString* callTitle = snapshot.call_meta.calendar_title[0] ? menu_text(snapshot.call_meta.calendar_title)
                             : snapshot.call_meta.window_title[0] ? menu_text(snapshot.call_meta.window_title) : nil;
        subtitle = callTitle.length ? callTitle : ASTR(@"Live translation active");
        if (snapshot.config.live_translation)
            subtitle = [NSString stringWithFormat:@"%@ · %@", ASTR(@"Live translation"), @"English → Italian"];
    }
    if (pending) {
        if (_recordingTransitionPending || st == ASCOLTO_STATE_STOPPING) {
            heading = st == ASCOLTO_STATE_STOPPING || recording ? @"Saving session…" : (deferred ? @"Starting recording…" : @"Starting transcription…");
            subtitle = @"Waiting for permission or audio device";
        } else {
            heading = @"Updating settings…";
        }
    }
    if (modelLoading) {
        heading = @"Starting transcription…";
        subtitle = selectedModel ? menu_text(selectedModel->message) : @"Loading the selected model…";
    } else if (modelChecking && st == ASCOLTO_STATE_IDLE) {
        heading = @"Checking selected model…";
        subtitle = @"Verifying downloaded files before transcription can start";
    }
    if (!deferred && localModels.error[0] && !pending && !modelChecking) {
        heading = @"Local transcription needs attention";
        subtitle = menu_text(localModels.error);
    }
    if (snapshot.settings_error && !pending) {
        heading = @"Settings could not be saved";
        subtitle = @"Previous settings kept. Review database permissions.";
    }
    if (snapshot.storage_error && !pending) {
        heading = deferred ? @"Recording storage failed" : @"Transcript storage failed";
        subtitle = @"Local files retained. Review storage before starting another call.";
    }
    NSMenuItem* header = [[NSMenuItem alloc] initWithTitle:heading action:nil keyEquivalent:@""];
    NSView* headerView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 64)];
    NSButton* mark = [[NSButton alloc] initWithFrame:NSMakeRect(12, 20, 30, 30)];
    mark.bordered = NO;
    mark.title = @"";
    mark.image = ascolto_status_icon(recording && !pending, st == ASCOLTO_STATE_PAUSED, pending);
    mark.imagePosition = NSImageOnly;
    mark.enabled = NO;
    [headerView addSubview:mark];
    if (recording && !pending) {
        AscoltoRecordingBadge* badge = [[AscoltoRecordingBadge alloc] initWithFrame:mark.bounds];
        [mark addSubview:badge];
    }
    NSTextField* title = [NSTextField labelWithString:heading];
    title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(52, 34, 256, 21);
    [headerView addSubview:title];
    NSTextField* caption = [NSTextField labelWithString:subtitle];
    caption.font = [NSFont systemFontOfSize:11];
    caption.textColor = NSColor.secondaryLabelColor;
    caption.lineBreakMode = NSLineBreakByTruncatingTail;
    caption.frame = NSMakeRect(52, 13, 256, 18);
    caption.toolTip = subtitle;
    [headerView addSubview:caption];
    header.view = headerView;
    [_statusMenu addItem:header];
    [_statusMenu addItem:[NSMenuItem separatorItem]];

    /* Frequent actions only. */
    if (st == ASCOLTO_STATE_RECORDING || st == ASCOLTO_STATE_STOPPING) {
        NSMenuItem* stopItem = [self itemWithTitle:deferred ? @"Stop recording" : @"Stop transcription" action:@selector(onToggleRecording:) key:@"r"];
        if (st == ASCOLTO_STATE_STOPPING) stopItem.title = @"Finishing session…";
        stopItem.attributedTitle = [[NSAttributedString alloc] initWithString:stopItem.title attributes:@{NSForegroundColorAttributeName: NSColor.systemRedColor}];
        stopItem.enabled = !_sessionTransitionPending && st != ASCOLTO_STATE_STOPPING;
        [_statusMenu addItem:stopItem];
    } else {
        NSMenuItem* startItem = [self itemWithTitle:deferred ? ASTR(@"Start recording") : ASTR(@"Start transcription") action:@selector(onToggleRecording:) key:@"r"];
        if (_sessionTransitionPending || modelLoading) startItem.title = deferred ? @"Starting recording…" : @"Starting transcription…";
        else if (modelChecking) startItem.title = @"Checking selected model…";
        startItem.enabled = !pending && !modelChecking;
        [_statusMenu addItem:startItem];
    }

    NSMenuItem* liveItem = [self itemWithTitle:ASTR(@"Live translation") action:@selector(onToggleLiveTranslation:) key:@"l"];
    liveItem.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
    liveItem.state = snapshot.config.live_translation ? NSControlStateValueOn : NSControlStateValueOff;
    [_statusMenu addItem:liveItem];
    if (snapshot.config.live_translation) {
        [_statusMenu addItem:[self itemWithTitle:ASTR(@"Show translation panel") action:@selector(onShowLivePanel:) key:@""]];
    }

    NSMenuItem* openItem = [self itemWithTitle:ASTR(@"Open Ascolto") action:@selector(onOpenApp:) key:@"0"];
    [_statusMenu addItem:openItem];
    [_statusMenu addItem:[NSMenuItem separatorItem]];

    /* Latest phrase */
    NSMenuItem* phraseLabel = [self itemWithTitle:ASTR(@"Latest phrase") action:nil key:@""];
    phraseLabel.enabled = NO;
    [_statusMenu addItem:phraseLabel];
    NSString* phrase = nil;
    if (deferred) {
        phrase = @"Transcription: Runs locally after the call";
    } else if (snapshot.last_speaker[0] != '\0') {
        phrase = [NSString stringWithFormat:@"%@ [%@]: %@", @"Latest phrase", menu_text(snapshot.last_speaker), menu_text(snapshot.last_utterance_text)];
    } else if (snapshot.last_utterance_text[0]) {
        phrase = menu_text(snapshot.last_utterance_text);
    }
    if (phrase.length > 70) phrase = [[phrase substringToIndex:67] stringByAppendingString:@"..."];
    NSMenuItem* phraseItem = [self itemWithTitle:phrase ?: @"—" action:nil key:@""];
    phraseItem.enabled = NO;
    phraseItem.toolTip = phrase;
    [_statusMenu addItem:phraseItem];
    [_statusMenu addItem:[NSMenuItem separatorItem]];

    /* Local queue */
    if (deferred) {
        NSString* queueTitle = ASTR(@"Local transcription");
        if (!queue.available) queueTitle = [queueTitle stringByAppendingString: @" · Unavailable"];
        else if (queue.processing) queueTitle = [NSString stringWithFormat:@"%@ · %.0f%%", queueTitle, queue.total_frames > 0 ? 100.0 * queue.processed_frames / queue.total_frames : 0];
        else if (queue.queued_count > 0) queueTitle = [queueTitle stringByAppendingString:@" · Queued"];
        else if (queue.retry_job_id > 0) queueTitle = [queueTitle stringByAppendingString:@" · Needs attention"];
        NSMenuItem* queueRoot = [self itemWithTitle:queueTitle action:nil key:@""];
        NSMenu* queueMenu = [[NSMenu alloc] initWithTitle:@"Local transcription"];
        queueMenu.autoenablesItems = NO;
        NSMenuItem* counts = [self itemWithTitle:[NSString stringWithFormat:@"%d queued · %d failed", queue.queued_count, queue.failed_count] action:nil key:@""];
        counts.enabled = NO; [queueMenu addItem:counts];
        if (queue.job_id > 0) {
            NSString* jobTitle = [NSString stringWithFormat:@"Job %lld · %@", (long long)queue.job_id, menu_text(queue.model_id)];
            NSMenuItem* job = [self itemWithTitle:jobTitle action:nil key:@""];
            job.enabled = NO; [queueMenu addItem:job];
        }
        if (queue.error_code[0]) {
            NSString* message = [menu_text(queue.error_code) stringByReplacingOccurrencesOfString:@"_" withString:@" "];
            NSMenuItem* error = [self itemWithTitle:message action:nil key:@""];
            error.enabled = NO; [queueMenu addItem:error];
        }
        [queueMenu addItem:[NSMenuItem separatorItem]];
        NSMenuItem* cancel = [self itemWithTitle:@"Cancel local transcription" action:@selector(onCancelLocalTranscription:) key:@""];
        cancel.representedObject = @(queue.cancel_job_id);
        cancel.enabled = queue.available && queue.cancel_job_id > 0 && !_terminationPending;
        [queueMenu addItem:cancel];
        NSMenuItem* retry = [self itemWithTitle:@"Resume latest local transcription" action:@selector(onRetryLocalTranscription:) key:@""];
        retry.representedObject = @(queue.retry_job_id);
        retry.enabled = queue.available && queue.retry_job_id > 0 && !_terminationPending;
        [queueMenu addItem:retry];
        queueRoot.submenu = queueMenu;
        [_statusMenu addItem:queueRoot];
    }

    NSMenuItem* activityItem = [self itemWithTitle:ASTR(@"Activity & diagnostics") action:@selector(onActivity:) key:@""];
    [_statusMenu addItem:activityItem];
    if (_settingsWindow.attentionCount > 0) {
        NSMenuItem* attention = [self itemWithTitle:[NSString stringWithFormat:@"%ld calls need attention…", (long)_settingsWindow.attentionCount] action:@selector(onActivity:) key:@""];
        [_statusMenu addItem:attention];
    }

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
    NSMenu* sysSub = [[NSMenu alloc] initWithTitle:@"Audio di sistema"];
    NSMenuItem* autoSysItem = [self itemWithTitle:@"Automatic" action:@selector(onSelectSysDevice:) key:@""];
    autoSysItem.tag = 0;
    if (snapshot.config.sys_device_id == 0) autoSysItem.state = NSControlStateValueOn;
    [sysSub addItem:autoSysItem];
    [sysSub addItem:[NSMenuItem separatorItem]];
    for (int i = 0; i < n_devs; i++) {
        if (!devs[i].is_input) continue;
        NSMenuItem* di = [self itemWithTitle:[NSString stringWithUTF8String:devs[i].device_name] action:@selector(onSelectSysDevice:) key:@""];
        di.tag = (NSInteger)devs[i].device_id;
        if (snapshot.config.sys_device_id == devs[i].device_id) di.state = NSControlStateValueOn;
        [sysSub addItem:di];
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
    _settingsMenus = @{@"languageMenu": langMenu, @"micMenu": micSub, @"sysMenu": sysSub, @"speakersMenu": diarSub};

    /* Archive and session details stay available without cluttering the menu. */
    NSMenuItem* detailRoot = [self itemWithTitle:@"Archivio e stato" action:nil key:@""];
    NSMenu* details = [[NSMenu alloc] initWithTitle:@"Archivio e stato"];
    details.autoenablesItems = NO;
    NSMenuItem* openLastItem = [self itemWithTitle:@"Open latest transcript" action:@selector(onOpenLastTranscript:) key:@"o"];
    openLastItem.enabled = snapshot.current_md_path[0] != 0;
    [details addItem:openLastItem];
    [details addItem:[self itemWithTitle:@"Open archive folder…" action:@selector(onOpenOutputFolder:) key:@""]];
    [details addItem:[NSMenuItem separatorItem]];
    NSMenuItem* aiRecap = [self itemWithTitle:@"Generate latest recap" action:@selector(onRunRecap:) key:@""];
    aiRecap.enabled = snapshot.current_md_path[0] && !recording && st != ASCOLTO_STATE_STOPPING &&
        (!deferred || (!queue.processing && queue.queued_count == 0));
    [details addItem:aiRecap];
    [details addItem:[NSMenuItem separatorItem]];
    BOOL audioCaptureAllowed = snapshot.audio_capture_permission == ASCOLTO_PERMISSION_GRANTED;
    NSMenuItem* permItem = [self itemWithTitle:audioCaptureAllowed ? @"Call audio capture: Allowed" : @"Allow call audio capture…" action:@selector(onRequestSysAudioPermission:) key:@""];
    permItem.enabled = !audioCaptureAllowed;
    [details addItem:permItem];
    if (!snapshot.call_meta.ax_trusted)
        [details addItem:[self itemWithTitle:@"Allow Accessibility access…" action:@selector(onRequestAccessibility:) key:@""]];
    if (!snapshot.call_meta.calendar_authorized)
        [details addItem:[self itemWithTitle:@"Allow Calendar access…" action:@selector(onRequestCalendar:) key:@""]];
    [details addItem:[NSMenuItem separatorItem]];
    NSMenuItem* autoItem = [self itemWithTitle:@"Automatic monitoring" action:@selector(onToggleAutoTrigger:) key:@""];
    autoItem.state = snapshot.config.auto_trigger_mic ? NSControlStateValueOn : NSControlStateValueOff;
    [details addItem:[self itemWithTitle:@"Rivedi introduzione" action:@selector(onShowOnboarding:) key:@""]];
    [details addItem:autoItem];
    NSMenuItem* pauseMenu = [self itemWithTitle:@"Pause monitoring" action:@selector(onTogglePause:) key:@""];
    pauseMenu.title = snapshot.config.paused ? @"Resume monitoring" : @"Pause monitoring";
    [details addItem:pauseMenu];
    detailRoot.submenu = details;
    [_statusMenu addItem:detailRoot];

    [_statusMenu addItem:[NSMenuItem separatorItem]];
    [_statusMenu addItem:[self itemWithTitle:ASTR(@"Settings…") action:@selector(onSettings:) key:@","]];
    [_statusMenu addItem:[self itemWithTitle:ASTR(@"Quit Ascolto") action:@selector(onQuit:) key:@"q"]];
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
                    if ([action isEqual:@"use"]) ascolto_local_models_select(app->local_models, model.UTF8String);
                    else if ([action isEqual:@"remove"]) ascolto_local_models_remove(app->local_models, model.UTF8String);
                    else ascolto_local_models_download(app->local_models, model.UTF8String);
                }];
            };
            values[@"localModels"] = [NSValue valueWithPointer:owner.app->local_models];
            values[@"config"] = menu_text(snapshot.config.config_path);
            values[@"output"] = menu_text(snapshot.config.output_dir);
            values[@"automatic"] = @(snapshot.config.auto_trigger_mic);
            values[@"saveAudio"] = @(snapshot.config.save_audio);
            values[@"cloudRecap"] = @(snapshot.config.cloud_recap);
            values[@"tts"] = @(snapshot.config.recap_tts);
            values[@"busy"] = @(owner.sessionTransitionPending || owner.terminationPending);
            values[@"microphonePermission"] = @(snapshot.microphone_permission);
            values[@"audioCapturePermission"] = @(snapshot.audio_capture_permission);
            values[@"accessibilityPermission"] = @(snapshot.accessibility_permission);
            values[@"calendarPermission"] = @(snapshot.calendar_permission);
            values[@"state"] = @(snapshot.state);
            values[@"paused"] = @(snapshot.config.paused);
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
    if (!self.livePanel) self.livePanel = [[AscoltoLivePanel alloc] initWithApp:_app];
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
    if (enable) [self showLivePanel];
    else [self.livePanel hide];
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
        ascolto_live_app_set_paused(app, !snapshot.config.paused);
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
        ascolto_live_app_set_devices(app, mic_id, snapshot.config.sys_device_id);
    }];
}

- (void)onSelectSysDevice:(NSMenuItem*)sender {
    uint32_t sys_id = (uint32_t)sender.tag;
    [self performSessionAction:^(ascolto_live_app_t* app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(app, &snapshot);
        ascolto_live_app_set_devices(app, snapshot.config.mic_device_id, sys_id);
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
    if (snapshot.audio_capture_permission == ASCOLTO_PERMISSION_GRANTED) return;
    /* The consent prompt belongs to the Screen & System Audio Recording TCC
       service that also gates Core Audio process taps. Ask for it before
       deep-linking so macOS registers the app and can show the prompt. */
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        bool granted = CGRequestScreenCaptureAccess();
        ascolto_diagnostic("Call audio permission request granted=%d duration_ms=%.0f",
                           granted, (CFAbsoluteTimeGetCurrent() - started) * 1000.0);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!granted) [self openPrivacyPane:@"Privacy_ScreenCapture"];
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

- (void)onQuit:(id)sender {
    [_settingsWindow stopActivityRefresh];
    [_settingsWindow cancelWorker];
    (void)sender;
    [NSApp terminate:nil];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    [_settingsWindow cancelWorker];
    [_settingsWindow stopActivityRefresh];
    if (_terminationPending) return NSTerminateLater;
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
        NSMenuItem* windowItem=[[NSMenuItem alloc] initWithTitle:@"Window" action:nil keyEquivalent:@""];
        NSMenu* windowMenu=[[NSMenu alloc] initWithTitle:@"Window"];
        [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
        [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
        NSMenuItem* fullScreen=[windowMenu addItemWithTitle:@"Toggle Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
        fullScreen.keyEquivalentModifierMask=NSEventModifierFlagCommand|NSEventModifierFlagControl;
        [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        windowItem.submenu=windowMenu; [mainMenu addItem:windowItem];
        nsApp.mainMenu=mainMenu; nsApp.windowsMenu=windowMenu;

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
                printf("[permission-smoke] microphone-state=%d audio-state=%d snapshot-microphone=%d snapshot-audio=%d\n",
                       (int)ascolto_macos_microphone_permission_state(),
                       (int)ascolto_macos_audio_capture_permission_state(),
                       (int)snapshot.microphone_permission,
                       (int)snapshot.audio_capture_permission);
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
