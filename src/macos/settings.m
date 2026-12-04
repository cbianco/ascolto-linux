#import "settings.h"
#import "activity.h"
#import "app_icon.h"
#import "theme.h"
#import "strings.h"
#import "calls.h"
#import "live_panel.h"
#include "ascolto.h"
#include "ascolto/ai_settings.h"
#include "ascolto/local_stt.h"
#include "live_refiner.h"

static NSString* display_path(NSString* path);

/* Settings subpages under Advanced keep the same title band as the first-level pages. */
static const CGFloat AscoltoAdvancedHeaderHeight = 100;

/* Explicit foreground drawing keeps the branded button readable in key and
 * inactive windows, independently of AppKit's bezel/tint rendering. */
@interface AscoltoChatGPTButton : NSButton
@end
@implementation AscoltoChatGPTButton
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* background = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1, 1) xRadius:6 yRadius:6];
    [(self.highlighted ? [NSColor colorWithWhite:0.16 alpha:1] : NSColor.blackColor) setFill];
    [background fill];
    CGFloat opacity = self.enabled ? 1 : 0.5;
    NSDictionary* attributes = @{NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor.whiteColor colorWithAlphaComponent:opacity]};
    NSSize titleSize = [self.title sizeWithAttributes:attributes];
    CGFloat logoSize = self.image ? 20 : 0, gap = self.image ? 8 : 0;
    CGFloat x = (NSWidth(self.bounds) - titleSize.width - logoSize - gap) / 2;
    if (self.image) {
        NSImage* source = self.image;
        NSImage* foreground = [NSImage imageWithSize:NSMakeSize(20, 20) flipped:NO drawingHandler:^BOOL(NSRect bounds) {
            [source drawInRect:bounds];
            [NSColor.whiteColor setFill];
            NSRectFillUsingOperation(bounds, NSCompositingOperationSourceIn);
            return YES;
        }];
        [foreground drawInRect:NSMakeRect(x, (NSHeight(self.bounds) - logoSize) / 2, logoSize, logoSize)
            fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:opacity respectFlipped:YES hints:nil];
    }
    [self.title drawAtPoint:NSMakePoint(x + logoSize + gap, (NSHeight(self.bounds) - titleSize.height) / 2) withAttributes:attributes];
    if (self.window.firstResponder == self) {
        [NSGraphicsContext saveGraphicsState];
        NSSetFocusRingStyle(NSFocusRingOnly);
        [background fill];
        [NSGraphicsContext restoreGraphicsState];
    }
}
@end

@interface AscoltoSettingsCanvas : NSView
@end
@implementation AscoltoSettingsCanvas
- (BOOL)isFlipped { return YES; }
@end

@interface AscoltoSettingsWindow () <NSWindowDelegate, NSMenuDelegate>
@property (copy) NSDictionary* (^options)(void);
@property (weak) id actionTarget;
@property NSView* page;
@property NSView* sidebar;
@property NSInteger nemotronBits;
@property NSScrollView* pageScroll;
@property NSView* canvas;
@property BOOL nativeMenuTracking;
@property NSMutableArray<NSPopUpButton*>* nativePopups;
@property NSString* category;
/* Advanced is one settings page with a Cloud transcription and an Activity
   subpage; both keep Avanzate selected in the sidebar. */
@property NSString* advancedPage;
@property NSView* advancedHeader;
@property NSView* advancedQueue;
@property CGFloat advancedActivityInset;
@property NSTextField* localQueueNote;
@property NSButton* localQueueResume;
@property NSButton* localQueueCancel;
@property NSString* localQueueSignature;
@property NSString* provider;
@property NSDictionary* settings;
@property NSTextField* notice;
@property NSTextField* archiveLocation;
@property NSSecureTextField* secureKey;
@property NSTextField* plainKey;
@property NSPopUpButton* model;
@property NSPopUpButton* language;
@property NSPopUpButton* transcriptionModel;
@property NSButton* audioConsent;
@property NSButton* autoTranscription;
@property NSTextField* keywords;
@property NSPopUpButton* account;
@property NSButton* automatic;
@property NSSwitch* monitoring;
/* Reached from refreshNativeValues so the switch follows the session, not only
   the moment its page was built. */
@property NSSwitch* liveTranslationSwitch;
/* The live-correction row follows the model downloads and the saved value. */
@property NSSwitch* liveCorrectionSwitch;
@property NSTextField* liveCorrectionNote;
@property NSButton* liveCorrectionDownload;
@property NSButton* saveAudio;
@property NSMapTable<NSSwitch*, NSTextField*>* imageToggles;
@property NSButton* connect;
@property NSButton* useProvider;
@property NSButton* microphonePermissionButton;
@property NSButton* audioPermissionButton;
@property NSButton* accessibilityPermissionButton;
@property NSButton* calendarPermissionButton;
@property NSMutableArray<NSDictionary*>* permissionRows;
@property NSTask* worker;
@property BOOL busy;
@property BOOL closing;
@property NSString* message;
@property NSString* pendingTask;
@property NSString* latestAIOutput;
@property NSInteger transcriptionTab;
@property NSView* localRows;
@property uint64_t localRevision;
@property BOOL renderingLocal;
@property BOOL lastLocalBusy;
@property AscoltoActivityViewController* activity;
@property AscoltoCallsViewController* calls;
@property NSArray<NSButton*>* navigationButtons;
@property NSArray<NSButton*>* pageButtons;
@property NSStackView* pageNavigation;
@property NSView* settingsBadge;
@property NSTextField* settingsBadgeCount;
@property NSLayoutConstraint* settingsBadgeCenter;
@property BOOL userNavigated;
@property CGFloat contentHeight;
@property NSString* builtCategory;
@property NSTextField* brandLabel;
@property NSTextField* subtitleLabel;
@property NSWindow* modelSheetWindow;
@property BOOL modelSheetOpen;
@property BOOL showExperimental;
@property NSTextField* currentModelSub;
@property NSWindow* disconnectSheetWindow;
@property BOOL disconnectSheetOpen;

- (void)layoutSharedWindow;
- (ascolto_local_models_t*)localModels;
- (void)renderLocalModels;
- (void)openModelSheet:(id)sender;
- (void)closeModelSheet:(id)sender;
- (void)toggleExperimentalModels:(id)sender;
- (void)presentModelSheet;
- (void)presentDisconnectSheet;
- (void)selectServicePopup:(NSPopUpButton*)sender;
- (void)summaryModelChanged:(NSPopUpButton*)sender;
- (BOOL)confirmGoPolicyIfNeeded;
- (void)summaryLanguageChanged:(NSPopUpButton*)sender;
- (void)toggleAutomaticSummaries:(NSSwitch*)sender;

@end


@interface AscoltoSettingsWindow (Pages)
- (void)buildProviders;
- (void)buildLiveTranslation;
- (void)buildGeneral;
- (void)buildPermissions;
- (void)buildTranscription;
- (CGFloat)transcriptionRow:(NSString*)title note:(NSString*)note detail:(NSTextField**)detail control:(NSView*)control in:(NSView*)card y:(CGFloat)y;
- (void)buildAdvanced;
- (void)buildCloudTranscription;
- (void)buildAdvancedActivity;
- (void)advancedHeader:(NSString*)title;
- (NSView*)beginSubpage:(NSString*)title;
- (NSDictionary*)transcriptionPreferences;
- (NSDictionary*)localQueueSnapshot;
- (NSString*)localQueueSignature:(NSDictionary*)queue;
- (void)buildLocalQueuePanel:(NSDictionary*)queue;
- (CGFloat)liveCorrectionRowIn:(NSView*)card y:(CGFloat*)y snapshot:(const ascolto_local_models_snapshot_t*)snapshot;
- (void)refreshLiveCorrectionRowWithSnapshot:(const ascolto_local_models_snapshot_t*)snapshot;
@end

/* Sidebar row from the redesign: quiet by default, card pill when selected. */
@interface AscoltoNavigationButton : NSButton
@end
@implementation AscoltoNavigationButton
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    self.bordered = NO;
    self.buttonType = NSButtonTypeToggle;
    self.alignment = NSTextAlignmentLeft;
    self.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    self.wantsLayer = YES;
    self.layer.cornerRadius = 10;
    self.contentTintColor = AscoltoTheme.muted;
    self.focusRingType = NSFocusRingTypeNone;
    return self;
}
- (void)setState:(NSInteger)state {
    [super setState:state];
    [self updateStyle];
}
- (void)updateStyle {
    BOOL on = self.state == NSControlStateValueOn;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = (on ? AscoltoTheme.card : [NSColor clearColor]).CGColor;
    }];
    self.font = [NSFont systemFontOfSize:13 weight:on ? NSFontWeightSemibold : NSFontWeightMedium];
    self.contentTintColor = on ? AscoltoTheme.ink : AscoltoTheme.muted;
    NSMutableParagraphStyle* indented = [[NSMutableParagraphStyle alloc] init];
    indented.firstLineHeadIndent = 12;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title attributes:@{NSFontAttributeName: self.font,
        NSForegroundColorAttributeName: on ? AscoltoTheme.ink : AscoltoTheme.muted, NSParagraphStyleAttributeName: indented}];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateStyle]; }
@end

/* Sidebar badge: never steals the click from the row underneath. */
@interface AscoltoPassThroughView : NSView
@end
@implementation AscoltoPassThroughView
- (NSView*)hitTest:(NSPoint)point { (void)point; return nil; }
@end

@implementation AscoltoSettingsWindow

- (instancetype)initWithOptions:(NSDictionary* (^)(void))options target:(id)target {
    NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1020, 780)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (self) {
        _options = [options copy]; _actionTarget = target;
        _provider = @"opencode-zen";
        _category = @"Call";
        window.title = @"Ascolto";
        window.titleVisibility = NSWindowTitleHidden;
        window.titlebarAppearsTransparent = YES;
        window.styleMask |= NSWindowStyleMaskFullSizeContentView;
        window.backgroundColor = AscoltoTheme.surface;
        window.delegate = self;
        window.releasedWhenClosed = NO;
        window.contentMinSize = NSMakeSize(900, 540);
        window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        [window center];
        AscoltoFillView* sidebar = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 220, 780)];
        sidebar.fillColor = AscoltoTheme.subtle;
        sidebar.topLeftOrigin = NO;
        sidebar.cornerRadius = 0;
        _sidebar = sidebar;
        sidebar.autoresizingMask = NSViewHeightSizable;
        [window.contentView addSubview:sidebar];

        /* The app icon itself. Unbundled binaries (bin/ascolto, tests) have no
           icon resource, so they read the source artwork beside bin/. */
        NSImageView* earMark = [[NSImageView alloc] initWithFrame:NSZeroRect];
        NSString* iconPath = [NSBundle.mainBundle pathForResource:@"Ascolto" ofType:@"icns"]
            ?: [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"../assets/ascolto-app-icon.png"];
        earMark.image = [[NSImage alloc] initWithContentsOfFile:iconPath]
            ?: [NSImage imageNamed:NSImageNameApplicationIcon];
        earMark.imageScaling = NSImageScaleProportionallyUpOrDown;
        earMark.identifier = @"sidebarBrandIcon";
        earMark.accessibilityElement = NO;
        earMark.translatesAutoresizingMaskIntoConstraints = NO;
        [sidebar addSubview:earMark];
        NSTextField* brand = [self label:@"Ascolto" size:17 bold:YES];
        brand.textColor = AscoltoTheme.ink;
        brand.translatesAutoresizingMaskIntoConstraints = NO;
        [sidebar addSubview:brand];
        NSTextField* subtitle = [self label:ASTR(@"on this Mac") size:11 bold:NO];
        subtitle.textColor = AscoltoTheme.muted;
        subtitle.translatesAutoresizingMaskIntoConstraints = NO;
        [sidebar addSubview:subtitle];

        /* Two destinations only: Call and Settings. Settings pages are indented
           under the Settings row while one is open. */
        NSArray* topLevel = @[@"Call", @"Settings"];
        NSArray* pages = @[@"General", @"Permissions", @"Transcription", @"Live translation", @"AI summaries", @"Advanced"];
        NSMutableArray* navigation = [NSMutableArray array];
        NSMutableArray* pageButtons = [NSMutableArray array];
        NSStackView* nav = [[NSStackView alloc] initWithFrame:NSZeroRect];
        nav.orientation = NSUserInterfaceLayoutOrientationVertical;
        nav.alignment = NSLayoutAttributeLeading;
        nav.spacing = 4;
        nav.translatesAutoresizingMaskIntoConstraints = NO;
        [sidebar addSubview:nav];
        NSStackView* pageNav = [[NSStackView alloc] initWithFrame:NSZeroRect];
        pageNav.orientation = NSUserInterfaceLayoutOrientationVertical;
        pageNav.alignment = NSLayoutAttributeLeading;
        pageNav.spacing = 2;
        pageNav.translatesAutoresizingMaskIntoConstraints = NO;
        pageNav.hidden = YES;
        [sidebar addSubview:pageNav];
        for (NSString* identifier in topLevel) {
            NSString* title = [identifier isEqual:@"Call"] ? ASTR(@"Call") : ASTR(@"Settings");
            AscoltoNavigationButton* button = [[AscoltoNavigationButton alloc] initWithFrame:NSZeroRect];
            button.title = title;
            button.target = self;
            button.action = @selector(selectCategory:);
            button.identifier = identifier;
            button.translatesAutoresizingMaskIntoConstraints = NO;
            [button.heightAnchor constraintEqualToConstant:32].active = YES;
            [nav addArrangedSubview:button];
            [navigation addObject:button];
        }
        for (NSString* identifier in pages) {
            AscoltoNavigationButton* button = [[AscoltoNavigationButton alloc] initWithFrame:NSZeroRect];
            button.title = ASTR(identifier);
            button.target = self;
            button.action = @selector(selectCategory:);
            button.identifier = identifier;
            button.translatesAutoresizingMaskIntoConstraints = NO;
            [button.heightAnchor constraintEqualToConstant:30].active = YES;
            [pageNav addArrangedSubview:button];
            [pageButtons addObject:button];
            [navigation addObject:button];
        }
        _pageNavigation = pageNav;
        _pageButtons = pageButtons;
        NSString* version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSTextField* footer = [self label:version ? [@"Menu bar · v" stringByAppendingString:version] : @"Menu bar"
                                     size:10 bold:NO];
        footer.textColor = AscoltoTheme.muted;
        footer.translatesAutoresizingMaskIntoConstraints = NO;
        [sidebar addSubview:footer];

        /* Missing required permissions only: a quiet triangle and a count. */
        NSView* badge = [[AscoltoPassThroughView alloc] initWithFrame:NSZeroRect];
        badge.translatesAutoresizingMaskIntoConstraints = NO;
        badge.hidden = YES;
        badge.accessibilityRole = NSAccessibilityStaticTextRole;
        NSImageView* badgeIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        badgeIcon.image = [AscoltoTheme symbolNamed:@"exclamationmark.triangle.fill" pointSize:11 weight:NSFontWeightSemibold];
        badgeIcon.contentTintColor = [AscoltoTheme toneInk:AscoltoToneRequired];
        badgeIcon.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField* badgeCount = [self label:@"" size:11 bold:YES];
        badgeCount.textColor = [AscoltoTheme toneInk:AscoltoToneRequired];
        badgeCount.translatesAutoresizingMaskIntoConstraints = NO;
        NSStackView* badgeRow = [NSStackView stackViewWithViews:@[badgeIcon, badgeCount]];
        badgeRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        badgeRow.spacing = 3;
        badgeRow.translatesAutoresizingMaskIntoConstraints = NO;
        [badge addSubview:badgeRow];
        [sidebar addSubview:badge];
        _settingsBadge = badge;
        _settingsBadgeCount = badgeCount;
        _settingsBadgeCenter = [badge.centerYAnchor constraintEqualToAnchor:((NSButton*)navigation[1]).centerYAnchor];

        [NSLayoutConstraint activateConstraints:@[
            [earMark.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor constant:14],
            [earMark.topAnchor constraintEqualToAnchor:sidebar.topAnchor constant:34],
            [earMark.widthAnchor constraintEqualToConstant:32],
            [earMark.heightAnchor constraintEqualToConstant:32],
            [brand.leadingAnchor constraintEqualToAnchor:earMark.trailingAnchor constant:10],
            [brand.topAnchor constraintEqualToAnchor:earMark.topAnchor constant:-3],
            [subtitle.leadingAnchor constraintEqualToAnchor:brand.leadingAnchor],
            [subtitle.topAnchor constraintEqualToAnchor:brand.bottomAnchor constant:-2],
            [nav.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor constant:12],
            [nav.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor constant:-12],
            [nav.topAnchor constraintEqualToAnchor:earMark.bottomAnchor constant:26],
            [pageNav.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor constant:26],
            [pageNav.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor constant:-16],
            [pageNav.topAnchor constraintEqualToAnchor:nav.bottomAnchor constant:2],
            [footer.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor constant:20],
            [footer.bottomAnchor constraintEqualToAnchor:sidebar.bottomAnchor constant:-16],
            [badgeRow.leadingAnchor constraintEqualToAnchor:badge.leadingAnchor],
            [badgeRow.trailingAnchor constraintEqualToAnchor:badge.trailingAnchor],
            [badgeRow.topAnchor constraintEqualToAnchor:badge.topAnchor],
            [badgeRow.bottomAnchor constraintEqualToAnchor:badge.bottomAnchor],
            [badge.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor constant:-14],
            _settingsBadgeCenter,
        ]];
        for (NSButton* button in navigation)
            [button.widthAnchor constraintEqualToAnchor:button.superview.widthAnchor].active = YES;
        _navigationButtons = navigation;
        _brandLabel = brand; _subtitleLabel = subtitle;
        AscoltoFillView* page = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(220, 0, 800, 780)];
        page.fillColor = AscoltoTheme.surface;
        page.topLeftOrigin = NO;
        page.cornerRadius = 0;
        _page = page;
        _pageScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(220,0,800,780)];
        _pageScroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _pageScroll.hasVerticalScroller = YES; _pageScroll.hasHorizontalScroller = YES;
        _pageScroll.autohidesScrollers = YES;
        /* It runs under the transparent title bar and insets its content below
           it; its own white background would show as a band up there. */
        _pageScroll.drawsBackground = NO;
        _canvas = [[AscoltoSettingsCanvas alloc] initWithFrame:NSMakeRect(0,0,800,780)];
        _pageScroll.documentView = _canvas;
        [_canvas addSubview:_page];
        [window.contentView addSubview:_pageScroll];
        _activity = [[AscoltoActivityViewController alloc] initWithConfig:_options()[@"config"]];
        [self configureRetranscription];
        [self buildPage];
    }
    return self;
}

- (BOOL)callsCategory {
    return [_category isEqual:@"Call"];
}

- (BOOL)advancedActivity {
    return [_category isEqual:@"Advanced"] && [_advancedPage isEqual:@"Activity & diagnostics"];
}

- (void)layoutSharedWindow {
    NSSize available = _pageScroll.contentView.bounds.size;
    BOOL activity = [self advancedActivity];
    BOOL calls = [self callsCategory];
    /* The strip under the transparent title bar shows the window: match the
       page below it, the calls screen or the settings surface. */
    self.window.backgroundColor = calls ? AscoltoTheme.screen : AscoltoTheme.surface;
    NSSize pageSize = calls ? NSMakeSize(MAX(680, available.width), MAX(420, available.height))
                     : NSMakeSize(MAX(activity ? 680 : 800, available.width),
                                  activity ? MAX(400,available.height) : MAX(_contentHeight, available.height));
    _canvas.frame = NSMakeRect(0,0,pageSize.width,MAX(pageSize.height,available.height));
    _page.frame = NSMakeRect(0,0,pageSize.width,pageSize.height);
    if (_advancedHeader)
        _advancedHeader.frame = NSMakeRect(0, pageSize.height - AscoltoAdvancedHeaderHeight, pageSize.width, AscoltoAdvancedHeaderHeight);
    if (_advancedQueue)
        _advancedQueue.frame = NSMakeRect(0, pageSize.height - AscoltoAdvancedHeaderHeight - _advancedActivityInset,
            pageSize.width, _advancedActivityInset);
    if (activity)
        _activity.view.frame = NSMakeRect(0, 0, pageSize.width,
            MAX(200, pageSize.height - AscoltoAdvancedHeaderHeight - _advancedActivityInset));
    if (calls) {
        _calls.view.frame = _page.bounds;
    }
}

- (void)windowDidResize:(NSNotification*)notification { (void)notification; [self layoutSharedWindow]; }
- (void)windowDidEnterFullScreen:(NSNotification*)notification { (void)notification; [self layoutSharedWindow]; }
- (void)windowDidExitFullScreen:(NSNotification*)notification { (void)notification; [self layoutSharedWindow]; }

- (NSTextField*)label:(NSString*)text size:(CGFloat)size bold:(BOOL)bold {
    NSTextField* label = [NSTextField wrappingLabelWithString:text ?: @""];
    label.font = bold ? [NSFont systemFontOfSize:size weight:NSFontWeightSemibold] : [NSFont systemFontOfSize:size];
    return label;
}

- (NSButton*)button:(NSString*)title action:(SEL)action {
    return [NSButton buttonWithTitle:title target:self action:action];
}

- (void)selectCategory:(NSButton*)sender {
    _category = [sender.identifier isEqual:@"Settings"] ? @"General" : sender.identifier;
    _advancedPage = nil;
    _userNavigated = YES;

    [self buildPage];
    if (!_busy) [self request:@{@"action": @"section", @"section":_category}];
}

- (void)buildPage {
    if (getenv("ASCOLTO_UI_DEBUG")) fprintf(stderr, "[ui] build section %s\n", _category.UTF8String);
    for (NSView* view in _page.subviews.copy) [view removeFromSuperview];
    _nativePopups = [NSMutableArray array];
    [self.sidebar setNeedsDisplay:YES];
    [self.page setNeedsDisplay:YES];
    [self updateSidebar];
    _localRows = nil;
    _advancedHeader = nil;
    _advancedQueue = nil; _advancedActivityInset = 0;
    _localQueueNote = nil; _localQueueResume = nil; _localQueueCancel = nil;
    _transcriptionModel = nil; _audioConsent = nil; _autoTranscription = nil; _keywords = nil;
    _notice = nil; _archiveLocation = nil; _monitoring = nil; _saveAudio = nil; _imageToggles = nil;
    _liveCorrectionSwitch = nil; _liveCorrectionNote = nil; _liveCorrectionDownload = nil;
    _microphonePermissionButton = nil; _audioPermissionButton = nil;
    _accessibilityPermissionButton = nil; _calendarPermissionButton = nil;
    _permissionRows = [NSMutableArray array];
    _contentHeight = 0;
    [self layoutSharedWindow];
    if (![_builtCategory isEqual:_category]) {
        [_pageScroll.contentView scrollToPoint:NSZeroPoint];
        [_pageScroll reflectScrolledClipView:_pageScroll.contentView];
        _builtCategory = _category;
    }
    if ([_category isEqual:@"Call"]) {
        AscoltoCallsViewController* calls = [self callsController];
        calls.view.frame = _page.bounds;
        calls.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [_page addSubview:calls.view];
        [calls reload];
        return;
    }
    if ([_category isEqual:@"AI providers"] || [_category isEqual:@"AI summaries"]) {
        [self buildProviders];
        if (_disconnectSheetOpen) [self presentDisconnectSheet];
    }
    else if ([_category isEqual:@"Live translation"]) [self buildLiveTranslation];
    else if ([_category isEqual:@"General"]) [self buildGeneral];
    else if ([_category isEqual:@"Permissions"]) [self buildPermissions];
    else if ([_category isEqual:@"Transcription"]) {
        [self buildTranscription];
        if (_modelSheetOpen) [self presentModelSheet];
    }
    else if ([_category isEqual:@"Advanced"]) [self buildAdvanced];
    if (![_category isEqual:@"Transcription"] && _modelSheetOpen) {
        [self closeModelSheet:nil];
    }
    if (![_category isEqual:@"AI providers"] && ![_category isEqual:@"AI summaries"] && _disconnectSheetOpen) {
        [self cancelDisconnectSheet:nil];
    }
    [self refreshNativeValues];
}

- (BOOL)settingsCategory {
    return ![self callsCategory];
}

/* The sidebar is the same everywhere: Call and Settings on top, settings pages
   indented below while one of them is open. */
- (void)updateSidebar {
    BOOL settings = [self settingsCategory];
    _brandLabel.stringValue = @"Ascolto";
    _subtitleLabel.stringValue = ASTR(@"on this Mac");
    _pageNavigation.hidden = !settings;
    for (NSButton* button in _navigationButtons) {
        button.title = [button.identifier isEqual:@"Call"] ? ASTR(@"Call") : ASTR(button.identifier);
        BOOL matches = [button.identifier isEqual:_category];
        if (!matches && [button.identifier isEqual:@"AI summaries"] && [_category isEqual:@"AI providers"]) matches = YES;
        if (!matches && [button.identifier isEqual:@"AI providers"] && [_category isEqual:@"AI summaries"]) matches = YES;
        button.state = matches ? NSControlStateValueOn : NSControlStateValueOff;
        if ([button.identifier isEqual:@"Settings"]) {
            /* Open settings read as the section heading, not as a selected row. */
            button.state = NSControlStateValueOff;
            button.font = [NSFont systemFontOfSize:13 weight:settings ? NSFontWeightSemibold : NSFontWeightMedium];
            button.contentTintColor = settings ? AscoltoTheme.ink : AscoltoTheme.muted;
            NSMutableParagraphStyle* style = [[NSMutableParagraphStyle alloc] init];
            style.firstLineHeadIndent = 12;
            button.attributedTitle = [[NSAttributedString alloc] initWithString:button.title attributes:@{
                NSFontAttributeName: button.font, NSForegroundColorAttributeName: settings ? AscoltoTheme.ink : AscoltoTheme.muted,
                NSParagraphStyleAttributeName: style}];
        } else {
            [(AscoltoNavigationButton*)button updateStyle];
        }
    }
    for (NSButton* button in _pageButtons) [(AscoltoNavigationButton*)button updateStyle];
    /* The permission badge sits on the Settings row while Call is open and on
       the Permissions row while a settings page is open. */
    NSButton* badgeAnchor = (NSButton*)_navigationButtons[1];
    if (settings) {
        for (NSButton* button in _pageButtons)
            if ([button.identifier isEqual:@"Permissions"]) badgeAnchor = button;
    }
    NSLayoutConstraint* center = [_settingsBadge.centerYAnchor constraintEqualToAnchor:badgeAnchor.centerYAnchor];
    _settingsBadgeCenter.active = NO;
    center.active = YES;
    _settingsBadgeCenter = center;
    [_pageNavigation setNeedsLayout:YES];
    [self refreshShellBadge];
}

- (void)refreshShellBadge {
    NSDictionary* values = _options();
    NSInteger missing = ([values[@"microphonePermission"] integerValue] != ASCOLTO_PERMISSION_GRANTED ? 1 : 0)
                      + ([values[@"audioCapturePermission"] integerValue] != ASCOLTO_PERMISSION_GRANTED ? 1 : 0);
    _settingsBadge.hidden = missing == 0;
    _settingsBadgeCount.stringValue = [NSString stringWithFormat:@"%ld", (long)missing];
    _settingsBadge.accessibilityLabel = missing == 1 ? ASTR(@"1 permission missing")
        : [NSString stringWithFormat:ASTR(@"%ld permissions missing"), (long)missing];
}

- (void)selectCategoryIdentifier:(NSString*)identifier {
    if (getenv("ASCOLTO_UI_DEBUG")) fprintf(stderr, "[ui] select section %s\n", identifier.UTF8String);
    _category = [identifier isEqual:@"Home"] ? @"Call" : identifier;
    if ([_category isEqual:@"Recording"]) _category = @"Transcription";
    _advancedPage = nil;
    if ([identifier isEqual:@"Activity & diagnostics"]) {
        _category = @"Advanced";
        _advancedPage = @"Activity & diagnostics";
    }
    _userNavigated = YES;
    [self buildPage];
    if (!_busy) [self request:@{@"action": @"section", @"section":_category}];
}

- (NSDictionary*)dashboardSnapshot {
    NSDictionary* values = _options();
    NSDictionary* preferences = _settings;
    BOOL automatic = preferences[@"automatic_recaps"] ? [preferences[@"automatic_recaps"] boolValue] : [values[@"cloudRecap"] boolValue];
    NSString* provider = nil;
    NSString* selected = preferences[@"selected_provider"];
    NSDictionary* profiles = preferences[@"profiles"];
    if ([selected isKindOfClass:NSString.class] && [profiles isKindOfClass:NSDictionary.class]) {
        NSDictionary* profile = profiles[selected];
        NSString* label = [profile[@"account_label"] isKindOfClass:NSString.class] ? profile[@"account_label"] : nil;
        provider = label.length ? [NSString stringWithFormat:@"%@ · %@", selected, label] : selected;
    }
    if (!provider.length) provider = values[@"aiLabel"] ?: @"";
    NSInteger mic = [values[@"microphonePermission"] integerValue];
    NSInteger audio = [values[@"audioCapturePermission"] integerValue];
    return @{
        @"state": values[@"state"] ?: @0,
        @"paused": values[@"paused"] ?: @NO,
        @"busy": values[@"busy"] ?: @NO,
        @"callTitle": values[@"callTitle"] ?: @"",
        @"elapsed": values[@"elapsed"] ?: @0,
        @"liveEnabled": values[@"liveEnabled"] ?: @NO,
        @"liveCorrection": values[@"liveCorrection"] ?: @YES,
        @"liveStatus": values[@"liveStatus"] ?: @"",
        @"livePhrase": values[@"livePhrase"] ?: @"",
        @"liveTranslation": values[@"liveTranslation"] ?: @"",
        @"liveTurns": values[@"liveTurns"] ?: @[],
        @"micPermission": @(mic),
        @"sysPermission": @(audio),
        @"axPermission": values[@"accessibilityPermission"] ?: @0,
        @"calendarPermission": values[@"calendarPermission"] ?: @0,
        @"aiActive": @(automatic),
        @"aiLabel": provider,
        @"setupIncomplete": @(mic != 2 || audio != 2),
        @"autoMonitoring": values[@"automatic"] ?: @YES,
        @"configPath": values[@"config"] ?: @"",
        @"recordingSessionID": values[@"sessionID"] ?: @0,
    };
}

- (AscoltoCallsViewController*)callsController {
    if (_calls) return _calls;
    _calls = [[AscoltoCallsViewController alloc] init];
    _calls.localModels = self.localModels;
    _calls.localModelsFixture = _options()[@"localModelsFixture"];
    __weak AscoltoSettingsWindow* weakSelf = self;
    _calls.localLanguageMenu = ^NSMenu* {
        AscoltoSettingsWindow* owner = weakSelf;
        return owner ? owner.options()[@"languageMenu"] : nil;
    };
    _calls.manageTranscriptionModels = ^{
        AscoltoSettingsWindow* owner = weakSelf;
        if (!owner) return;
        owner.category = @"Transcription";
        owner.transcriptionTab = 0;
        owner.userNavigated = YES;
        [owner buildPage];
        if (!owner.busy) [owner request:@{@"action": @"section", @"section": @"Transcription"}];
    };
    _calls.snapshot = ^NSDictionary* {
        AscoltoSettingsWindow* strongSelf = weakSelf;
        return strongSelf ? [strongSelf dashboardSnapshot] : @{};
    };
    _calls.openPath = ^(NSString* path) { [weakSelf openArchivedPath:path]; };
    _calls.openActivity = ^{ [weakSelf showActivity]; };
    _calls.openSettings = ^{ [weakSelf selectCategoryIdentifier:@"General"]; };
    /* The recording card's session actions stay on the menu controller's queue. */
    _calls.togglePause = ^{ void (^action)(void) = weakSelf.options()[@"togglePause"]; if (action) action(); };
    _calls.stopRecording = ^{ void (^action)(void) = weakSelf.options()[@"stopRecording"]; if (action) action(); };
    return _calls;
}

- (void)openArchivedPath:(NSString*)path {
    if (!path.length) return;
    BOOL directory = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory]) return;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path isDirectory:directory]];
}

- (void)selectPanelTextSize:(NSSegmentedControl*)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.selectedSegment forKey:@"livePanelTextSize"];
    [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
}

- (void)togglePanelDefaults:(NSButton*)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:sender.identifier];
    [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
}

- (ascolto_local_models_t*)localModels {
    return [_options()[@"localModels"] pointerValue];
}
- (void)selectTranscriptionTab:(NSSegmentedControl*)sender {
    _transcriptionTab = sender.selectedSegment; [self buildPage];
}
- (void)selectNemotronBits:(NSSegmentedControl*)sender {
    _nemotronBits = [sender tagForSegment:sender.selectedSegment];
    _showExperimental = YES;
    [self renderLocalModels];
}
- (void)toggleExperimentalModels:(id)sender {
    (void)sender;
    _showExperimental = !_showExperimental;
    [self renderLocalModels];
}
- (void)openModelSheet:(id)sender {
    (void)sender;
    _modelSheetOpen = YES;
    _showExperimental = NO;
    _nemotronBits = 0;
    [self presentModelSheet];
}
- (void)closeModelSheet:(id)sender {
    (void)sender;
    _modelSheetOpen = NO;
    if (_modelSheetWindow) {
        if (self.window.attachedSheet == _modelSheetWindow) {
            [self.window endSheet:_modelSheetWindow returnCode:NSModalResponseOK];
        }
        [_modelSheetWindow orderOut:nil];
    }
    [self buildPage];
}
- (void)presentModelSheet {
    if (!_modelSheetWindow) {
        NSPanel* panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 640, 576)
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        panel.titleVisibility = NSWindowTitleHidden;
        panel.titlebarAppearsTransparent = YES;
        panel.backgroundColor = NSColor.clearColor;
        panel.opaque = NO;
        panel.hasShadow = YES;
        _modelSheetWindow = panel;
    }

    AscoltoFillView* content = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 640, 576)];
    content.fillColor = AscoltoTheme.card;
    content.borderColor = AscoltoTheme.rule;
    content.borderWidth = 1.0;
    content.cornerRadius = 16.0;
    content.topLeftOrigin = YES;
    _modelSheetWindow.contentView = content;

    NSTextField* title = [NSTextField labelWithString:ASTR(@"Transcription model")];
    title.font = [NSFont systemFontOfSize:18 weight:NSFontWeightSemibold];
    title.textColor = AscoltoTheme.ink;
    title.frame = NSMakeRect(28, 24, 460, 24);
    [content addSubview:title];

    ascolto_local_models_snapshot_t snapshot;
    ascolto_local_models_snapshot([self localModels], &snapshot);
    NSData* fixture = _options()[@"localModelsFixture"];
    if (fixture.length == sizeof(snapshot)) memcpy(&snapshot, fixture.bytes, sizeof(snapshot));
    /* Report what the volume says, or that it is unknown: a placeholder number
       would read as measured free space. */
    uint64_t freeGB = (uint64_t)round(snapshot.available_bytes / 1e9);
    NSString* subText = snapshot.available_bytes == 0 || freeGB == 0
        ? ASTR(@"Runs on your Mac. Downloads only on request. Free space unavailable.")
        : [NSString stringWithFormat:ASTR(@"Runs on your Mac. Downloads only on request. %lld GB free."), (long long)freeGB];
    NSTextField* subtitle = [NSTextField labelWithString:subText];
    subtitle.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    subtitle.textColor = AscoltoTheme.muted;
    subtitle.frame = NSMakeRect(28, 50, 460, 18);
    [content addSubview:subtitle];

    NSButton* closeBtn = [NSButton buttonWithImage:[AscoltoTheme symbolNamed:@"xmark" pointSize:13 weight:NSFontWeightMedium] target:self action:@selector(closeModelSheet:)];
    closeBtn.bordered = NO;
    closeBtn.frame = NSMakeRect(640 - 28 - 24, 24, 24, 24);
    closeBtn.identifier = @"closeModelSheet";
    closeBtn.toolTip = ASTR(@"Close");
    closeBtn.accessibilityLabel = ASTR(@"Close");
    [content addSubview:closeBtn];

    AscoltoFillView* rows = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(28, 88, 584, 430)];
    rows.fillColor = NSColor.clearColor;
    rows.topLeftOrigin = YES;
    _localRows = rows;
    [content addSubview:rows];
    [self renderLocalModels];

    NSTextField* note = [NSTextField labelWithString:ASTR(@"The chosen model applies from the next call.")];
    note.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
    note.textColor = AscoltoTheme.muted;
    note.frame = NSMakeRect(28, 576 - 48, 400, 20);
    [content addSubview:note];

    AscoltoButton* done = [AscoltoButton title:ASTR(@"Done") style:AscoltoButtonStylePrimary target:self action:@selector(closeModelSheet:)];
    done.frame = NSMakeRect(640 - 28 - 88, 576 - 54, 88, 32);
    done.identifier = @"doneModelSheet";
    done.accessibilityLabel = ASTR(@"Done");
    [content addSubview:done];

    if (self.window.attachedSheet != _modelSheetWindow) {
        [self.window beginSheet:_modelSheetWindow completionHandler:^(NSModalResponse returnCode) {
            (void)returnCode;
        }];
    }
}
- (void)renderLocalModels {
    if (!_localRows || _renderingLocal) return;
    _renderingLocal = YES;
    for (NSView* view in _localRows.subviews.copy) [view removeFromSuperview];
    ascolto_local_models_snapshot_t snapshot;
    ascolto_local_models_snapshot([self localModels], &snapshot);
    NSData* fixture = _options()[@"localModelsFixture"];
    if (fixture.length == sizeof(snapshot)) memcpy(&snapshot, fixture.bytes, sizeof(snapshot));
    _localRevision = snapshot.revision;
    _lastLocalBusy = [_options()[@"busy"] boolValue];
    CGFloat wide = NSWidth(_localRows.bounds);
    if (wide < 100) wide = 584;

    int selBits = ascolto_nemotron_bits(snapshot.selected);
    if (!_nemotronBits) {
        _nemotronBits = selBits ?: 8;
        _showExperimental = selBits != 0;
    }

    CGFloat cardH = 72;
    CGFloat gap = 8;
    CGFloat y = 0;

    for (int i = 0; i < 4; i++) {
        ascolto_model_snapshot_t* model = &snapshot.models[i];
        BOOL isSelected = !strcmp(model->id, snapshot.selected);

        AscoltoFillView* card = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, y, wide, cardH)];
        card.fillColor = AscoltoTheme.card;
        card.borderColor = isSelected ? AscoltoTheme.primary : AscoltoTheme.rule;
        card.borderWidth = isSelected ? 1.5 : 1.0;
        card.cornerRadius = 10.0;
        card.topLeftOrigin = YES;
        [_localRows addSubview:card];

        NSString* displayName = @(model->name);
        if ([displayName isEqual:@"Whisper large-v3-turbo Q5"]) displayName = @"Whisper large-v3-turbo";
        NSTextField* nameLabel = [NSTextField labelWithString:displayName];
        nameLabel.font = [NSFont systemFontOfSize:14.5 weight:NSFontWeightSemibold];
        nameLabel.textColor = AscoltoTheme.ink;
        nameLabel.frame = NSMakeRect(18, y + 14, wide - 230, 20);
        [_localRows addSubview:nameLabel];

        NSString* subText = @"";
        if (i == 0) subText = ASTR(@"Included · lightweight · 17 MB");
        else if (i == 1) subText = ASTR(@"Closest to reference in our Italian test · 574 MB");
        else if (i == 2) subText = ASTR(@"Very fast, recognises language automatically · 941 MB");
        else if (i == 3) subText = ASTR(@"Uses more memory (about 7 GB) · 4.7 GB");
        if (model->message[0] && (model->state == ASCOLTO_MODEL_ERROR || model->state == ASCOLTO_MODEL_UNSUPPORTED)) subText = @(model->message);

        NSTextField* subLabel = [NSTextField labelWithString:subText];
        subLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
        subLabel.textColor = (model->state == ASCOLTO_MODEL_ERROR) ? NSColor.systemRedColor : AscoltoTheme.muted;
        subLabel.frame = NSMakeRect(18, y + 38, wide - 230, 18);
        [_localRows addSubview:subLabel];

        if (isSelected && (model->state == ASCOLTO_MODEL_INCLUDED || model->state == ASCOLTO_MODEL_READY)) {
            NSImageView* check = [[NSImageView alloc] initWithFrame:NSMakeRect(wide - 18 - 72, y + 26, 18, 18)];
            check.image = [AscoltoTheme symbolNamed:@"checkmark.circle.fill" pointSize:18 weight:NSFontWeightMedium];
            check.contentTintColor = AscoltoTheme.primary;
            [_localRows addSubview:check];

            NSTextField* inUse = [NSTextField labelWithString:ASTR(@"In use")];
            inUse.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
            inUse.textColor = AscoltoTheme.primary;
            inUse.frame = NSMakeRect(wide - 18 - 50, y + 26, 50, 20);
            [_localRows addSubview:inUse];
        } else if (model->state == ASCOLTO_MODEL_DOWNLOADING || model->state == ASCOLTO_MODEL_VERIFYING) {
            uint64_t transferred = model->transferred;
            uint64_t total = model->bytes ? model->bytes : 1;
            NSString* progStr = [NSString stringWithFormat:ASTR(@"%d of %d MB"), (int)round(transferred / 1e6), (int)round(total / 1e6)];
            NSTextField* progLabel = [NSTextField labelWithString:progStr];
            progLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
            progLabel.textColor = AscoltoTheme.muted;
            progLabel.alignment = NSTextAlignmentRight;
            progLabel.frame = NSMakeRect(wide - 18 - 74 - 14 - 100, y + 16, 100, 16);
            [_localRows addSubview:progLabel];

            AscoltoFillView* track = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(wide - 18 - 74 - 14 - 100, y + 38, 100, 4)];
            track.fillColor = AscoltoTheme.rule;
            track.cornerRadius = 2.0;
            track.topLeftOrigin = YES;
            CGFloat progressW = MAX(4, MIN(100, (CGFloat)(transferred / (double)total * 100.0)));
            AscoltoFillView* bar = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, progressW, 4)];
            bar.fillColor = AscoltoTheme.primary;
            bar.cornerRadius = 2.0;
            bar.topLeftOrigin = YES;
            [track addSubview:bar];
            [_localRows addSubview:track];

            AscoltoButton* cancelBtn = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];
            cancelBtn.identifier = [NSString stringWithFormat:@"cancel:%s", model->id];
            cancelBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Cancel"), displayName];
            cancelBtn.frame = NSMakeRect(wide - 18 - 74, y + 18, 74, 32);
            [_localRows addSubview:cancelBtn];
        } else if (model->state == ASCOLTO_MODEL_READY || (model->state == ASCOLTO_MODEL_INCLUDED && !isSelected)) {
            /* The bundled engine ships inside the app: it is usable without a
               download, so it must offer Use like a ready optional one. */
            AscoltoButton* useBtn = [AscoltoButton title:ASTR(@"Use") style:AscoltoButtonStylePrimary target:self action:@selector(localModelAction:)];
            useBtn.identifier = [NSString stringWithFormat:@"use:%s", model->id];
            useBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Use"), displayName];
            useBtn.frame = NSMakeRect(wide - 18 - 84 - 8 - 68, y + 18, 68, 32);
            [_localRows addSubview:useBtn];

            AscoltoButton* removeBtn = [AscoltoButton title:ASTR(@"Remove") style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];
            removeBtn.identifier = [NSString stringWithFormat:@"remove:%s", model->id];
            /* The bundled engine is not removable. */
            removeBtn.hidden = model->state == ASCOLTO_MODEL_INCLUDED;
            removeBtn.enabled = model->state != ASCOLTO_MODEL_INCLUDED;
            removeBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Remove"), displayName];
            removeBtn.frame = NSMakeRect(wide - 18 - 84, y + 18, 84, 32);
            [_localRows addSubview:removeBtn];
        } else {
            NSString* actionTitle = (model->state == ASCOLTO_MODEL_ERROR) ? ASTR(@"Retry download") : ASTR(@"Download");
            AscoltoButton* dlBtn = [AscoltoButton title:actionTitle style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];
            dlBtn.identifier = [NSString stringWithFormat:@"download:%s", model->id];
            dlBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", actionTitle, displayName];
            dlBtn.frame = NSMakeRect(wide - 18 - 98, y + 18, 98, 32);
            dlBtn.enabled = model->state != ASCOLTO_MODEL_UNSUPPORTED && model->state != ASCOLTO_MODEL_CHECKING;
            [_localRows addSubview:dlBtn];
        }

        y += cardH + gap;
    }

    if (!_showExperimental) {
        AscoltoFillView* expRow = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, y, wide, 52)];
        expRow.fillColor = AscoltoTheme.subtle;
        expRow.cornerRadius = 10.0;
        expRow.topLeftOrigin = YES;
        [_localRows addSubview:expRow];

        NSTextField* expLabel = [NSTextField labelWithString:ASTR(@"Experimental models (from 36 GB)")];
        expLabel.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
        expLabel.textColor = AscoltoTheme.ink;
        expLabel.frame = NSMakeRect(18, y + 16, wide - 60, 20);
        [_localRows addSubview:expLabel];

        NSImageView* chevron = [[NSImageView alloc] initWithFrame:NSMakeRect(wide - 18 - 14, y + 18, 14, 14)];
        chevron.image = [AscoltoTheme symbolNamed:@"chevron.right" pointSize:13 weight:NSFontWeightSemibold];
        chevron.contentTintColor = AscoltoTheme.muted;
        [_localRows addSubview:chevron];

        AscoltoButton* expBtn = [AscoltoButton title:@"" style:AscoltoButtonStyleText target:self action:@selector(toggleExperimentalModels:)];
        expBtn.frame = NSMakeRect(0, y, wide, 52);
        expBtn.identifier = @"experimentalModels";
        expBtn.accessibilityLabel = ASTR(@"Experimental models (from 36 GB)");
        expBtn.toolTip = ASTR(@"Experimental models (from 36 GB)");
        [_localRows addSubview:expBtn];
    } else {
        NSTextField* expHeader = [NSTextField labelWithString:ASTR(@"Experimental models (from 36 GB)")];
        expHeader.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
        expHeader.textColor = AscoltoTheme.muted;
        expHeader.frame = NSMakeRect(4, y, wide - 40, 20);
        [_localRows addSubview:expHeader];

        NSButton* chevronBtn = [NSButton buttonWithImage:[AscoltoTheme symbolNamed:@"chevron.down" pointSize:12 weight:NSFontWeightSemibold] target:self action:@selector(toggleExperimentalModels:)];
        chevronBtn.bordered = NO;
        chevronBtn.frame = NSMakeRect(wide - 24, y, 20, 20);
        chevronBtn.identifier = @"experimentalModels";
        chevronBtn.accessibilityLabel = ASTR(@"Experimental models (from 36 GB)");
        [_localRows addSubview:chevronBtn];
        y += 24;

        int bits = (_nemotronBits == 16) ? 16 : 8;
        const char* nemotronId = ascolto_nemotron_id(bits);
        ascolto_model_snapshot_t* nemoModel = NULL;
        for (int m = 4; m < ASCOLTO_LOCAL_MODEL_COUNT; m++) {
            if (!strcmp(snapshot.models[m].id, nemotronId)) { nemoModel = &snapshot.models[m]; break; }
        }
        BOOL isNemoSelected = nemoModel && !strcmp(nemoModel->id, snapshot.selected);

        AscoltoFillView* nemoCard = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, y, wide, 98)];
        nemoCard.fillColor = AscoltoTheme.card;
        nemoCard.borderColor = isNemoSelected ? AscoltoTheme.primary : AscoltoTheme.rule;
        nemoCard.borderWidth = isNemoSelected ? 1.5 : 1.0;
        nemoCard.cornerRadius = 10.0;
        nemoCard.topLeftOrigin = YES;
        [_localRows addSubview:nemoCard];

        NSTextField* nemoTitle = [NSTextField labelWithString:@"Nemotron 3.5 Transcribe"];
        nemoTitle.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
        nemoTitle.textColor = AscoltoTheme.ink;
        nemoTitle.frame = NSMakeRect(18, y + 12, wide - 230, 20);
        [_localRows addSubview:nemoTitle];

        NSSegmentedControl* precision = [NSSegmentedControl segmentedControlWithLabels:@[@"8 bit", @"16 bit"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectNemotronBits:)];
        precision.identifier = @"nemotronPrecision";
        precision.accessibilityLabel = @"Nemotron weight precision";
        precision.frame = NSMakeRect(18, y + 36, 160, 24);
        [precision setTag:8 forSegment:0];
        [precision setTag:16 forSegment:1];
        precision.selectedSegment = (bits == 16) ? 1 : 0;
        [_localRows addSubview:precision];

        NSString* nemoSub = (bits == 16) ? @"BF16 · cache SSD 4 GiB · latenza elevata · 67 GB"
                                         : @"Q8_0 · cache SSD 4 GiB · CPU / Metal · 36 GB";
        if (nemoModel && nemoModel->message[0]) nemoSub = @(nemoModel->message);
        NSTextField* nemoSubLabel = [NSTextField labelWithString:nemoSub];
        nemoSubLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
        nemoSubLabel.textColor = (nemoModel && nemoModel->state == ASCOLTO_MODEL_ERROR) ? NSColor.systemRedColor : AscoltoTheme.muted;
        nemoSubLabel.frame = NSMakeRect(18, y + 68, wide - 230, 18);
        [_localRows addSubview:nemoSubLabel];

        if (nemoModel) {
            if (isNemoSelected && nemoModel->state == ASCOLTO_MODEL_READY) {
                NSImageView* check = [[NSImageView alloc] initWithFrame:NSMakeRect(wide - 18 - 72, y + 38, 18, 18)];
                check.image = [AscoltoTheme symbolNamed:@"checkmark.circle.fill" pointSize:18 weight:NSFontWeightMedium];
                check.contentTintColor = AscoltoTheme.primary;
                [_localRows addSubview:check];

                NSTextField* inUse = [NSTextField labelWithString:ASTR(@"In use")];
                inUse.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
                inUse.textColor = AscoltoTheme.primary;
                inUse.frame = NSMakeRect(wide - 18 - 50, y + 38, 50, 20);
                [_localRows addSubview:inUse];
            } else if (nemoModel->state == ASCOLTO_MODEL_DOWNLOADING || nemoModel->state == ASCOLTO_MODEL_VERIFYING) {
                uint64_t transferred = nemoModel->transferred;
                uint64_t total = nemoModel->bytes ? nemoModel->bytes : 1;
                NSString* progStr = [NSString stringWithFormat:ASTR(@"%d of %d MB"), (int)round(transferred / 1e6), (int)round(total / 1e6)];
                NSTextField* progLabel = [NSTextField labelWithString:progStr];
                progLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
                progLabel.textColor = AscoltoTheme.muted;
                progLabel.alignment = NSTextAlignmentRight;
                progLabel.frame = NSMakeRect(wide - 18 - 74 - 14 - 100, y + 28, 100, 16);
                [_localRows addSubview:progLabel];

                AscoltoFillView* track = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(wide - 18 - 74 - 14 - 100, y + 48, 100, 4)];
                track.fillColor = AscoltoTheme.rule;
                track.cornerRadius = 2.0;
                track.topLeftOrigin = YES;
                CGFloat progressW = MAX(4, MIN(100, (CGFloat)(transferred / (double)total * 100.0)));
                AscoltoFillView* bar = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, progressW, 4)];
                bar.fillColor = AscoltoTheme.primary;
                bar.cornerRadius = 2.0;
                bar.topLeftOrigin = YES;
                [track addSubview:bar];
                [_localRows addSubview:track];

                AscoltoButton* cancelBtn = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];
                cancelBtn.identifier = [NSString stringWithFormat:@"cancel:%s", nemoModel->id];
                cancelBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Cancel"), @(nemoModel->name)];
                cancelBtn.frame = NSMakeRect(wide - 18 - 74, y + 32, 74, 32);
                [_localRows addSubview:cancelBtn];
            } else if (nemoModel->state == ASCOLTO_MODEL_READY) {
                AscoltoButton* useBtn = [AscoltoButton title:ASTR(@"Use") style:AscoltoButtonStylePrimary target:self action:@selector(localModelAction:)];
                useBtn.identifier = [NSString stringWithFormat:@"use:%s", nemoModel->id];
                useBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Use"), @(nemoModel->name)];
                useBtn.frame = NSMakeRect(wide - 18 - 84 - 8 - 68, y + 32, 68, 32);
                [_localRows addSubview:useBtn];

                AscoltoButton* removeBtn = [AscoltoButton title:ASTR(@"Remove") style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];
                removeBtn.identifier = [NSString stringWithFormat:@"remove:%s", nemoModel->id];
                removeBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Remove"), @(nemoModel->name)];
                removeBtn.frame = NSMakeRect(wide - 18 - 84, y + 32, 84, 32);
                [_localRows addSubview:removeBtn];
            } else {
                NSString* actionTitle = (nemoModel->state == ASCOLTO_MODEL_ERROR) ? ASTR(@"Retry download") : ASTR(@"Download");
                AscoltoButton* dlBtn = [AscoltoButton title:actionTitle style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];
                dlBtn.identifier = [NSString stringWithFormat:@"download:%s", nemoModel->id];
                dlBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", actionTitle, @(nemoModel->name)];
                dlBtn.frame = NSMakeRect(wide - 18 - 98, y + 32, 98, 32);
                dlBtn.enabled = nemoModel->state != ASCOLTO_MODEL_UNSUPPORTED && nemoModel->state != ASCOLTO_MODEL_CHECKING;
                [_localRows addSubview:dlBtn];
            }
        }
    }
    _renderingLocal = NO;
}
- (void)localModelAction:(NSButton*)sender {
    NSArray* parts = [sender.identifier componentsSeparatedByString:@":"];
    if (parts.count != 2) return;
    NSString* action = parts[0];
    NSString* model = parts[1];
    void (^perform)(NSString*, NSString*) = _options()[@"localModelAction"];
    if (perform) {
        perform(action, model);
    } else {
        ascolto_local_models_t* manager = [self localModels];
        if (manager) {
            if ([action isEqual:@"cancel"]) ascolto_local_models_cancel(manager, model.UTF8String);
            else if ([action isEqual:@"use"]) ascolto_local_models_select(manager, model.UTF8String);
            else if ([action isEqual:@"remove"]) ascolto_local_models_remove(manager, model.UTF8String);
            else if ([action isEqual:@"download"]) ascolto_local_models_download(manager, model.UTF8String);
        }
    }
    [self renderLocalModels];
    [self refreshModelInUse];
}

- (void)refreshModelInUse {
    if (!_currentModelSub) return;
    ascolto_local_models_snapshot_t snapshot;
    ascolto_local_models_snapshot([self localModels], &snapshot);
    NSData* fixture = _options()[@"localModelsFixture"];
    if (fixture.length == sizeof(snapshot)) memcpy(&snapshot, fixture.bytes, sizeof(snapshot));
    NSString* selectedName = @"Whistle";
    for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; i++) {
        if (!strcmp(snapshot.models[i].id, snapshot.selected)) {
            selectedName = @(snapshot.models[i].name);
            break;
        }
    }
    if ([selectedName isEqual:@"Whisper large-v3-turbo Q5"]) selectedName = @"Whisper large-v3-turbo";
    _currentModelSub.stringValue = [NSString stringWithFormat:@"%@ · %@", selectedName, ASTR(@"on this Mac")];
}
- (void)selectProvider:(NSButton*)sender {
    if (_busy) return;
    _provider = [sender.identifier isEqual:@"opencode"] ? @"opencode-zen" : sender.identifier;
    _message = nil; [self buildPage];
}
- (void)selectPlan:(NSSegmentedControl*)sender { _provider = sender.selectedSegment ? @"opencode-go" : @"opencode-zen"; _message = nil; [self buildPage]; }
- (void)revealKey:(NSButton*)sender {
    BOOL show = sender.state == NSControlStateValueOn;
    if (show) _plainKey.stringValue = _secureKey.stringValue; else _secureKey.stringValue = _plainKey.stringValue;
    _secureKey.hidden = show; _plainKey.hidden = !show;
}
- (void)connectKey:(id)sender {
    (void)sender;
    NSString* key = _secureKey.hidden ? _plainKey.stringValue : _secureKey.stringValue;
    [self request:@{@"action": @"connect", @"provider": _provider, @"key": key}];
    _secureKey.stringValue = @""; _plainKey.stringValue = @"";
}
- (void)signIn:(id)sender {
    (void)sender;
    NSMutableDictionary* request = [@{@"action": @"sign_in", @"provider": @"openai"} mutableCopy];
    NSString* account = _account.selectedItem.representedObject;
    if (account.length) request[@"account_id"] = account;
    [self request:request];
}
- (void)refreshModels:(id)sender { (void)sender; [self request:@{@"action": @"refresh_models", @"provider": _provider}]; }
- (void)useForRecaps:(id)sender {
    (void)sender;
    if (![self confirmGoPolicyIfNeeded]) return;
    [self request:@{@"action": @"use", @"provider": _provider, @"model": _model.selectedItem.representedObject ?: @"", @"acknowledge_go_policy": @([_provider isEqual:@"opencode-go"])}];
}
- (void)updatePreferences:(id)sender {
    (void)sender;
    [self request:@{@"action": @"preferences", @"language": _language.titleOfSelectedItem ?: @"Italian", @"automatic_recaps": @(_automatic.state == NSControlStateValueOn)}];
}
- (void)modelChanged:(id)sender { (void)sender; _useProvider.enabled = !_busy && [_model.selectedItem.representedObject length]; }
- (void)getAPIKey:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:[_provider hasPrefix:@"opencode"] ? @"https://opencode.ai/console" : @"https://openrouter.ai/settings/keys"]];
}
- (void)manageUsage:(id)sender { (void)sender; [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://chatgpt.com/settings/usage"]]; }
- (void)confirmDisconnect:(id)sender {
    (void)sender;
    _disconnectSheetOpen = YES;
    [self presentDisconnectSheet];
}

- (void)cancelDisconnectSheet:(id)sender {
    (void)sender;
    _disconnectSheetOpen = NO;
    if (_disconnectSheetWindow) {
        if (self.window.attachedSheet == _disconnectSheetWindow) {
            [self.window endSheet:_disconnectSheetWindow returnCode:NSModalResponseCancel];
        }
        [_disconnectSheetWindow orderOut:nil];
    }
}

- (void)confirmDisconnectSheet:(id)sender {
    (void)sender;
    _disconnectSheetOpen = NO;
    if (_disconnectSheetWindow) {
        if (self.window.attachedSheet == _disconnectSheetWindow) {
            [self.window endSheet:_disconnectSheetWindow returnCode:NSModalResponseOK];
        }
        [_disconnectSheetWindow orderOut:nil];
    }
    [self request:@{@"action": @"disconnect", @"provider": _provider}];
}

- (void)presentDisconnectSheet {
    if (!_disconnectSheetWindow) {
        NSPanel* panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 410, 190)
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        panel.titleVisibility = NSWindowTitleHidden;
        panel.titlebarAppearsTransparent = YES;
        panel.backgroundColor = NSColor.clearColor;
        panel.opaque = NO;
        panel.hasShadow = YES;
        panel.identifier = @"disconnectSheet";
        _disconnectSheetWindow = panel;
    }

    AscoltoFillView* content = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 410, 190)];
    content.fillColor = AscoltoTheme.card;
    content.borderColor = AscoltoTheme.rule;
    content.borderWidth = 1.0;
    content.cornerRadius = 16.0;
    content.topLeftOrigin = YES;
    _disconnectSheetWindow.contentView = content;

    NSString* providerName = [_provider isEqual:@"opencode-go"] ? @"OpenCode Go" : [_provider hasPrefix:@"opencode"] ? @"OpenCode Zen" : [_provider isEqual:@"openai"] ? @"OpenAI" : @"OpenRouter";
    NSString* titleText = [NSString stringWithFormat:ASTR(@"Disconnect %@?"), providerName];
    NSTextField* title = [NSTextField labelWithString:titleText];
    title.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    title.textColor = AscoltoTheme.ink;
    title.frame = NSMakeRect(28, 24, 354, 24);
    [content addSubview:title];

    NSString* bodyText = ASTR(@"The key is removed and automatic summaries are turned off. Transcripts and summaries already created remain.");
    NSTextField* body = [NSTextField wrappingLabelWithString:bodyText];
    body.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
    body.textColor = AscoltoTheme.muted;
    body.frame = NSMakeRect(28, 54, 354, 48);
    [content addSubview:body];

    CGFloat btnY = 122;
    AscoltoButton* cancelBtn = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(cancelDisconnectSheet:)];
    cancelBtn.frame = NSMakeRect(95, btnY, 92, 36);
    cancelBtn.identifier = @"cancelDisconnect";
    cancelBtn.accessibilityLabel = ASTR(@"Cancel");
    [content addSubview:cancelBtn];

    AscoltoButton* disconnectBtn = [AscoltoButton title:ASTR(@"Disconnect") style:AscoltoButtonStyleDestructive target:self action:@selector(confirmDisconnectSheet:)];
    disconnectBtn.frame = NSMakeRect(199, btnY, 116, 36);
    disconnectBtn.identifier = @"confirmDisconnect";
    disconnectBtn.accessibilityLabel = ASTR(@"Disconnect");
    [content addSubview:disconnectBtn];

    if (self.window.attachedSheet != _disconnectSheetWindow) {
        [self.window beginSheet:_disconnectSheetWindow completionHandler:^(NSModalResponse returnCode) {
            (void)returnCode;
        }];
    }
}

- (void)selectServicePopup:(NSPopUpButton*)sender {
    if (_busy) return;
    NSString* selected = sender.selectedItem.representedObject ?: @"openrouter";
    _provider = selected;
    _message = nil;
    [self buildPage];
}

/* A fresh connection can come back with an empty speech catalog; this is the
   dedicated action the page refers to. */
- (void)refreshSpeechModels:(id)sender {
    (void)sender;
    [self request:@{@"action": @"refresh_transcription_models"}];
}

/* Go is a coding plan: the first time a page binds it to recaps, the user
   confirms once; the worker saves that and recaps read it. */
- (BOOL)confirmGoPolicyIfNeeded {
    if (![_provider isEqual:@"opencode-go"] || [_settings[@"go_policy_acknowledged"] boolValue]) return YES;
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = ASTR(@"Use OpenCode Go for call recaps?");
    alert.informativeText = ASTR(@"Go is intended for coding agents. Confirm provider support before using it for call recaps. Ascolto identifies itself as a call recap app.");
    [alert addButtonWithTitle:ASTR(@"Use for recaps")];
    [alert addButtonWithTitle:ASTR(@"Cancel")];
    return [alert runModal] == NSAlertFirstButtonReturn;
}

- (void)summaryModelChanged:(NSPopUpButton*)sender {
    if (_busy) return;
    if (![self confirmGoPolicyIfNeeded]) { [self buildPage]; return; }
    NSString* modelId = sender.selectedItem.representedObject ?: sender.titleOfSelectedItem;
    [self request:@{@"action": @"use", @"provider": _provider, @"model": modelId ?: @"",
                    @"acknowledge_go_policy": @([_provider isEqual:@"opencode-go"])}];
}

- (void)summaryLanguageChanged:(NSPopUpButton*)sender {
    if (_busy) return;
    NSString* lang = sender.selectedItem.representedObject ?: sender.titleOfSelectedItem;
    /* The language is independent of the route: it never rebinds the pair. */
    [self request:@{@"action": @"preferences", @"language": lang ?: @"Italian", @"automatic_recaps": @([_settings[@"automatic_recaps"] boolValue])}];
}

- (NSDictionary*)automaticSummariesRequestForEnabled:(BOOL)enabled {
    /* The switch belongs to the page: it binds the provider and the model this
       page displays, so enabling it cannot turn on a different route. */
    NSString* modelId = [_model.selectedItem.representedObject isKindOfClass:NSString.class]
        ? _model.selectedItem.representedObject : nil;
    NSMutableDictionary* request = [@{@"action": @"preferences",
                                      @"language": _settings[@"language"] ?: @"Italian",
                                      @"automatic_recaps": @(enabled),
                                      @"provider": _provider ?: @""} mutableCopy];
    if (modelId.length) request[@"model"] = modelId;
    return request;
}

- (void)toggleAutomaticSummaries:(NSSwitch*)sender {
    if (_busy) return;
    BOOL enabled = sender.state == NSControlStateValueOn;
    if (enabled && ![self confirmGoPolicyIfNeeded]) { sender.state = NSControlStateValueOff; return; }
    NSMutableDictionary* request = [[self automaticSummariesRequestForEnabled:enabled] mutableCopy];
    if (enabled && [_provider isEqual:@"opencode-go"]) request[@"acknowledge_go_policy"] = @YES;
    [self request:request];
}

- (void)disconnectProvider:(id)sender {
    [self confirmDisconnect:sender];
}

- (void)request:(NSDictionary*)request {
    if (_busy) return;
    char script[2300], python[2300];
    if (ascolto_ai_worker_paths("ai_providers.py", script, sizeof(script), python, sizeof(python))) {
        _message = @"AI settings worker is missing. Rebuild the app bundle."; [self buildPage]; return;
    }
    _busy = YES;
    _message = [@[@"recap",@"provisional_recap",@"transcription",@"plan_transcription"] containsObject:request[@"action"]] ? @"Running the selected AI task…" : [request[@"action"] isEqual:@"sign_in"] ? @"Waiting for your browser… Complete sign-in, or cancel here to keep your existing connection." : @"Updating provider settings…";
    NSData* input = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];
    NSString* config = _options()[@"config"];
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = @[@"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", @"PYTHONDONTWRITEBYTECODE=1", @(python), @"-B", @(script), @"--config", config];
    NSPipe* inPipe = [NSPipe pipe]; NSPipe* outPipe = [NSPipe pipe];
    task.standardInput = inPipe; task.standardOutput = outPipe; task.standardError = [NSFileHandle fileHandleWithNullDevice];
    _worker = task;
    [self buildPage];
    __weak AscoltoSettingsWindow* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError* error;
        BOOL launched = weakSelf.worker == task && [task launchAndReturnError:&error];
        if (launched && weakSelf.worker != task) [task terminate];
        NSData* output = nil;
        if (launched) {
            @try { [inPipe.fileHandleForWriting writeData:input]; [inPipe.fileHandleForWriting closeFile]; output = [outPipe.fileHandleForReading readDataToEndOfFile]; [task waitUntilExit]; }
            @catch (NSException* exception) { (void)exception; }
        }
        NSDictionary* result = output ? [NSJSONSerialization JSONObjectWithData:output options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoSettingsWindow* strongSelf = weakSelf;
            if (!strongSelf || strongSelf.worker != task) return;
            strongSelf.worker = nil; strongSelf.busy = NO;
            /* Outcome only: action, provider, error code and HTTP status. The
               request carries the key, so nothing else of it is ever logged. */
            id status = [result[@"details"] isKindOfClass:NSDictionary.class] ? result[@"details"][@"http_status"] : nil;
            ascolto_diagnostic("AI provider action=%s provider=%s ok=%d error=%s http_status=%s",
                               [request[@"action"] description].UTF8String ?: "",
                               [request[@"provider"] description].UTF8String ?: "",
                               [result[@"ok"] boolValue], result ? ([result[@"error"] description].UTF8String ?: "") : "no_output",
                               status ? [status description].UTF8String : "");
            if ([result[@"ok"] boolValue]) {
                NSString* openPath=result[@"result"][@"open_path"];if([openPath isKindOfClass:NSString.class])[[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:openPath]];
                if(!strongSelf.settings && !strongSelf.userNavigated){NSString* saved=result[@"settings"][@"settings_section"];if([@[@"Activity & diagnostics",@"Advanced",@"General",@"Permissions",@"AI providers",@"AI summaries",@"Transcription",@"Live translation",@"Recording"] containsObject:saved]){strongSelf.category=[saved isEqual:@"Activity & diagnostics"]?@"Advanced":([saved isEqual:@"Recording"]?@"Transcription":saved);strongSelf.advancedPage=[saved isEqual:@"Activity & diagnostics"]?saved:nil;}}
                strongSelf.settings = result[@"settings"];
                if([result[@"result"][@"session_dir"] isKindOfClass:NSString.class])strongSelf.latestAIOutput=result[@"result"][@"session_dir"];
                if ([request[@"action"] isEqual:@"use"] || ([request[@"action"] isEqual:@"preferences"] && [request[@"automatic_recaps"] boolValue]))
                    [NSApp sendAction:@selector(onSelectAIRecap:) to:strongSelf.actionTarget from:strongSelf];
                strongSelf.message = [result[@"message"] length] ? result[@"message"] : nil;
            } else strongSelf.message = result[@"message"] ?: @"The AI worker could not start. Check your Python installation and run make recap-deps.";
            [strongSelf buildPage];
            if(strongSelf.pendingTask && !strongSelf.closing){NSString* pending=strongSelf.pendingTask;strongSelf.pendingTask=nil;[strongSelf request:@{@"action":pending}];return;}
            if ([strongSelf.settings[@"profiles"][@"openai"][@"welcome_pending"] boolValue] && !strongSelf.closing) {
                NSAlert* welcome = [[NSAlert alloc] init]; welcome.messageText = @"You're using your ChatGPT plan";
                welcome.informativeText = @"Eligible AI requests use your ChatGPT plan. Manage usage in ChatGPT settings. Ascolto sends only transcript text for recaps after your explicit selection.";
                [welcome addButtonWithTitle:@"Got it"]; [welcome runModal];
                [strongSelf request:@{@"action": @"acknowledge_plan"}];
            }
        });
    });
}

- (void)openAIOutput:(id)sender { (void)sender; if(_latestAIOutput)[[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:_latestAIOutput]]; }
- (void)saveKeywords:(id)sender { (void)sender; [self request:@{@"action":@"keywords",@"text":_keywords.stringValue ?: @""}]; }
- (void)refreshTranscription:(id)sender { (void)sender; [self request:@{@"action":@"refresh_transcription_models"}]; }
/* No Settings action works on “the latest session”: cloud preferences only
   configure the next calls, and the Activity subpage owns recovery. */
- (void)saveCloudPreferences {
    if (_busy) return;
    NSString* model = _transcriptionModel.selectedItem.representedObject ?: @"";
    BOOL consent = _audioConsent.state == NSControlStateValueOn;
    BOOL automatic = model.length && consent && _autoTranscription.state == NSControlStateValueOn;
    [self request:@{@"action":@"transcription_preferences", @"provider":@"openrouter", @"model":model,
        @"cloud_audio_opt_in":@(consent), @"enabled":@(automatic)}];
}
- (void)selectCloudTranscriptionModel:(NSPopUpButton*)sender { (void)sender; [self saveCloudPreferences]; }
- (void)toggleCloudAudioConsent:(NSButton*)sender { (void)sender; [self saveCloudPreferences]; }
- (void)toggleAutomaticCloudTranscription:(NSButton*)sender { (void)sender; [self saveCloudPreferences]; }
- (void)openAdvancedPage:(NSButton*)sender {
    if (_busy) return;
    _advancedPage = [sender.identifier isEqual:@"advancedActivity"] ? @"Activity & diagnostics" : @"Cloud transcription";
    [self buildPage];
    if ([_advancedPage isEqual:@"Activity & diagnostics"]) [_activity showActivity];
}
- (void)localQueueAction:(NSButton*)sender {
    void (^perform)(NSString*, NSNumber*) = _options()[@"localQueueAction"];
    if (!perform) return;
    perform([sender.identifier isEqual:@"localQueueResume"] ? @"resume" : @"cancel", @(sender.tag));
    [self buildPage];
}
- (void)openArchiveItem:(NSButton*)sender { [self request:@{@"action":@"archive_path",@"kind":sender.identifier}]; }

- (void)performAITask:(NSString*)action {
    _closing=NO; _category=@"Advanced"; _advancedPage=@"Activity & diagnostics";
    [self presentMainWindow];
    if(_busy){_pendingTask=action;[self buildPage];}else [self request:@{@"action":action}];
}
- (void)cancelRequest:(id)sender { (void)sender; [self cancelWorker]; _message = @"Cancelled. Your existing connection has been kept."; [self buildPage]; }
- (void)cancelWorker { _pendingTask=nil; NSTask* task = _worker; _worker = nil; _busy = NO; if (task.running) [task terminate]; }
- (void)windowWillClose:(NSNotification*)notification {
    (void)notification; _closing = YES; [self cancelWorker];
    [_calls stopLoading];
    _secureKey.stringValue = @""; _plainKey.stringValue = @"";
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}
- (void)presentMainWindow {
    // Remain a regular app while the window is open, including when inactive,
    // hidden or minimized, so the Dock and Command-Tab can restore it.
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    ascolto_apply_application_icon();
    if (self.window.miniaturized) [self.window deminiaturize:nil];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
- (void)windowDidBecomeKey:(NSNotification*)notification {
    (void)notification;
    ascolto_apply_application_icon();
}
- (void)showSection:(NSString*)identifier {
    _closing = NO;
    [self selectCategoryIdentifier:identifier];
    [self presentMainWindow];
}

- (void)showCalls {
    _closing = NO;
    [self selectCategoryIdentifier:@"Call"];
    [self presentMainWindow];
}

- (void)showCallForSession:(int64_t)sessionID {
    [self showCalls];
    [[self callsController] openSession:sessionID];
}

- (void)showCallForSession:(int64_t)sessionID revealImage:(int64_t)imageID {
    [self showCalls];
    [[self callsController] openSession:sessionID revealImage:imageID];
}

- (void)selectInterfaceLanguagePreference:(NSPopUpButton*)sender {
    NSString* preference = sender.selectedItem.representedObject ?: @"system";
    if ([preference isEqual:@"system"]) AscoltoSetFollowSystemLanguage(YES);
    else AscoltoSetUILanguagePreference(preference);
    [NSUserDefaults.standardUserDefaults setObject:AscoltoUILanguagePreference() forKey:@"uiLanguage"];
    [self rebuildNavigationTitles];
    [self buildPage];
}

- (void)rebuildNavigationTitles {
    for (NSButton* button in _navigationButtons) {
        NSString* identifier = button.identifier;
        button.title = [identifier isEqual:@"Call"] ? ASTR(@"Call") : ASTR(identifier);
    }
    [self updateSidebar];
}

- (void)presentWindow {
    _closing = NO; [self buildPage]; [self presentMainWindow];
}

/* The Settings destination opens at its first page when the window is on Call. */
- (void)showSettings {
    _closing = NO;
    if ([self callsCategory]) _category = @"General";
    [self buildPage]; [self presentMainWindow];
    if (!_settings && !_busy) [self request:@{@"action": @"status"}];
}
- (void)showActivity {
    _closing=NO; _userNavigated=YES; _category=@"Advanced";
    _advancedPage=@"Activity & diagnostics";
    [self buildPage];
    [self presentMainWindow];
    [_activity showActivity];
}
/* Recovery of a failed transcription opens the call's own choice; the sheet
 * and its preparation live in the call detail, on the shared window. */
- (void)configureRetranscription {
    __weak AscoltoSettingsWindow* weakSelf=self;
    _activity.openRetranscription = ^(int64_t sessionID, NSString* language, void (^completion)(BOOL, NSString*)) {
        AscoltoSettingsWindow* owner=weakSelf; if(!owner) return;
        [[owner callsController] presentRetranscriptionForSession:sessionID language:language
                                                            window:owner.window completion:completion];
    };
}
- (NSInteger)attentionCount { return _activity.attentionCount; }
- (void)stopActivityRefresh { [_activity stopRefreshing]; }
- (void)menuWillOpen:(NSMenu*)menu { (void)menu; _nativeMenuTracking = YES; }
- (void)menuDidClose:(NSMenu*)menu { (void)menu; _nativeMenuTracking = NO; }
- (void)refreshNativeValues {
    NSDictionary* values = _options();
    if ([self advancedActivity]) {
        NSDictionary* queue = [self localQueueSnapshot];
        NSString* signature = [self localQueueSignature:queue];
        if (![signature isEqual:_localQueueSignature]) { [self buildPage]; return; }
    }
    if (_localRows) {
        ascolto_local_models_snapshot_t snapshot; ascolto_local_models_snapshot([self localModels], &snapshot);
        if (snapshot.revision != _localRevision || _lastLocalBusy != [values[@"busy"] boolValue]) [self renderLocalModels];
    }
    if (_liveCorrectionSwitch) {
        ascolto_local_models_snapshot_t snapshot; ascolto_local_models_snapshot([self localModels], &snapshot);
        NSData* fixture = values[@"localModelsFixture"];
        if (fixture.length == sizeof(snapshot)) memcpy(&snapshot, fixture.bytes, sizeof(snapshot));
        [self refreshLiveCorrectionRowWithSnapshot:&snapshot];
    }
    _archiveLocation.stringValue = display_path(values[@"output"]);
    [self.sidebar setNeedsDisplay:YES];
    [self.page setNeedsDisplay:YES];
    [self refreshShellBadge];
    if (_calls && [self callsCategory]) [_calls refreshSetup];
    _monitoring.state = [values[@"automatic"] boolValue]; _saveAudio.state = [values[@"saveAudio"] boolValue];
    for (NSSwitch* toggle in _imageToggles) {
        NSNumber* current = values[@"currentCallImages"][toggle.identifier];
        toggle.state = [values[toggle.identifier] ?: @YES boolValue];
        NSTextField* status = [_imageToggles objectForKey:toggle];
        NSString* label = current ? (current.boolValue ? ASTR(@"On for this call") : ASTR(@"Off for this call")) : @"";
        if (![status.stringValue isEqual:label]) status.stringValue = label;
        toggle.accessibilityHelp = label;
    }
    if (self.liveTranslationSwitch) {
        NSControlStateValue wanted = [values[@"liveEnabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        if (self.liveTranslationSwitch.state != wanted) self.liveTranslationSwitch.state = wanted;
    }
    if (!_nativeMenuTracking) {
        for (NSPopUpButton* popup in _nativePopups) {
            NSMenu* menu = values[popup.identifier];
            if (!menu) continue;
            popup.menu = [menu copy]; popup.menu.delegate = self;
            for (NSMenuItem* item in popup.itemArray) if (item.state == NSControlStateValueOn) [popup selectItem:item];
        }
    }
    BOOL enabled = ![values[@"busy"] boolValue];
    _monitoring.enabled = enabled; _saveAudio.enabled = enabled;
    for (NSDictionary* row in _permissionRows) {
        NSString* key = row[@"key"];
        BOOL required = [row[@"required"] boolValue];
        NSInteger state = [values[key] integerValue];
        BOOL granted = state == ASCOLTO_PERMISSION_GRANTED;
        /* A pending request reads as work in progress, never as a dead button. */
        BOOL checking = !granted && [values[[key stringByAppendingString:@"Checking"]] boolValue];
        NSString* status = granted ? ASTR(@"Granted") : checking ? ASTR(@"Checking…") : required ? ASTR(@"Missing") : ASTR(@"Inactive");
        AscoltoTone tone = granted ? AscoltoToneSuccess : required ? AscoltoToneRequired : AscoltoToneOptional;
        NSString* symbol = granted ? @"checkmark.circle.fill" : required ? @"xmark.circle.fill" : @"minus.circle.fill";
        NSTextField* label = row[@"status"];
        NSImageView* icon = row[@"icon"];
        AscoltoButton* button = row[@"button"];
        label.stringValue = status;
        label.textColor = [AscoltoTheme toneInk:tone];
        icon.image = [AscoltoTheme symbolNamed:symbol pointSize:13 weight:NSFontWeightSemibold];
        icon.contentTintColor = [AscoltoTheme toneInk:tone];
        icon.accessibilityLabel = status;
        NSProgressIndicator* spinner = row[@"spinner"];
        icon.hidden = checking;
        spinner.hidden = !checking;
        if (checking) [spinner startAnimation:nil]; else [spinner stopAnimation:nil];
        if (checking) label.textColor = AscoltoTheme.muted;
        button.hidden = granted;
        button.enabled = enabled && !checking;
        ((AscoltoButton*)button).style = required ? AscoltoButtonStylePrimary : AscoltoButtonStylePlain;
        [(AscoltoButton*)button setTitle:ASTR(@"Allow")];
    }
}
@end

/* Path shown in General: the home folder is implied instead of repeated. */
static NSString* display_path(NSString* path) {
    NSString* display = [path ?: @"" stringByAbbreviatingWithTildeInPath];
    return [display hasPrefix:@"~/"] ? [display substringFromIndex:2] : display;
}

#include "settings_pages.inc"
