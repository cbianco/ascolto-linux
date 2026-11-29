#import "settings.h"
#import "activity.h"
#import "app_icon.h"
#import "theme.h"
#import "strings.h"
#import "calls.h"
#include "ascolto.h"
#include "ascolto/ai_settings.h"
#include "ascolto/local_stt.h"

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
@property NSButton* saveAudio;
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

- (void)layoutSharedWindow;
- (ascolto_local_models_t*)localModels;
- (void)renderLocalModels;

@end


@interface AscoltoSettingsWindow (Pages)
- (void)buildProviders;
- (void)buildLiveTranslation;
- (void)buildGeneral;
- (void)buildPermissions;
- (void)buildTranscription;
- (void)buildRecording;
- (void)buildAdvanced;
- (void)buildCloudTranscription;
- (void)buildAdvancedActivity;
- (void)advancedHeader:(NSString*)title;
- (NSView*)beginSubpage:(NSString*)title;
- (NSDictionary*)transcriptionPreferences;
- (NSDictionary*)localQueueSnapshot;
- (NSString*)localQueueSignature:(NSDictionary*)queue;
- (void)buildLocalQueuePanel:(NSDictionary*)queue;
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

        /* The app icon itself; unbundled test binaries have no icon resource. */
        NSImageView* earMark = [[NSImageView alloc] initWithFrame:NSZeroRect];
        NSString* iconPath = [NSBundle.mainBundle pathForResource:@"Ascolto" ofType:@"icns"];
        earMark.image = iconPath ? [[NSImage alloc] initWithContentsOfFile:iconPath]
                                 : [NSImage imageNamed:NSImageNameApplicationIcon];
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
        NSArray* pages = @[@"General", @"Permissions", @"AI providers", @"Transcription", @"Live translation", @"Recording", @"Advanced"];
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
        _canvas = [[AscoltoSettingsCanvas alloc] initWithFrame:NSMakeRect(0,0,800,780)];
        _pageScroll.documentView = _canvas;
        [_canvas addSubview:_page];
        [window.contentView addSubview:_pageScroll];
        _activity = [[AscoltoActivityViewController alloc] initWithConfig:_options()[@"config"]];
        [self configureActivity];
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
    _notice = nil; _archiveLocation = nil; _monitoring = nil; _saveAudio = nil;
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
    if ([_category isEqual:@"AI providers"]) [self buildProviders];
    else if ([_category isEqual:@"Live translation"]) [self buildLiveTranslation];
    else if ([_category isEqual:@"General"]) [self buildGeneral];
    else if ([_category isEqual:@"Permissions"]) [self buildPermissions];
    else if ([_category isEqual:@"Transcription"]) [self buildTranscription];
    else if ([_category isEqual:@"Recording"]) [self buildRecording];
    else if ([_category isEqual:@"Advanced"]) [self buildAdvanced];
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
        button.state = [button.identifier isEqual:_category] ? NSControlStateValueOn : NSControlStateValueOff;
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
        @"liveStatus": values[@"liveStatus"] ?: @"",
        @"livePhrase": values[@"livePhrase"] ?: @"",
        @"liveTranslation": values[@"liveTranslation"] ?: @"",
        @"micPermission": @(mic),
        @"sysPermission": @(audio),
        @"axPermission": values[@"accessibilityPermission"] ?: @0,
        @"calendarPermission": values[@"calendarPermission"] ?: @0,
        @"aiActive": @(automatic),
        @"aiLabel": provider,
        @"setupIncomplete": @(mic != 2 || audio != 2),
        @"autoMonitoring": values[@"automatic"] ?: @YES,
        @"configPath": values[@"config"] ?: @"",
    };
}

- (AscoltoCallsViewController*)callsController {
    if (_calls) return _calls;
    _calls = [[AscoltoCallsViewController alloc] init];
    _calls.localModels = self.localModels;
    __weak AscoltoSettingsWindow* weakSelf = self;
    _calls.snapshot = ^NSDictionary* {
        AscoltoSettingsWindow* strongSelf = weakSelf;
        return strongSelf ? [strongSelf dashboardSnapshot] : @{};
    };
    _calls.openPath = ^(NSString* path) { [weakSelf openArchivedPath:path]; };
    _calls.openActivity = ^{ [weakSelf showActivity]; };
    _calls.openSettings = ^{ [weakSelf selectCategoryIdentifier:@"General"]; };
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
}

- (void)togglePanelDefaults:(NSButton*)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:sender.identifier];
}

- (ascolto_local_models_t*)localModels {
    return [_options()[@"localModels"] pointerValue];
}
- (void)selectTranscriptionTab:(NSSegmentedControl*)sender {
    _transcriptionTab = sender.selectedSegment; [self buildPage];
}
- (void)selectNemotronBits:(NSSegmentedControl*)sender {
    _nemotronBits = [sender tagForSegment:sender.selectedSegment];
    [self renderLocalModels];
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
    CGFloat wide=_localRows.bounds.size.width, text=wide-170;
    NSString* selected=@(snapshot.selected);NSString* active=@(snapshot.active);
    for(int i=0;i<ASCOLTO_LOCAL_MODEL_COUNT;i++){if(!strcmp(snapshot.models[i].id,snapshot.selected))selected=@(snapshot.models[i].name);if(!strcmp(snapshot.models[i].id,snapshot.active))active=@(snapshot.models[i].name);}
    NSString* status = snapshot.active[0] ? [NSString stringWithFormat:@"Transcribing with %@ · Next call: %@", active, selected] : [NSString stringWithFormat:@"Next call: %@ · %.2f GB available", selected, snapshot.available_bytes / 1e9];
    if (snapshot.error[0]) status = @(snapshot.error);
    CGFloat top=_localRows.bounds.size.height-38;
    NSTextField* header=[self label:status size:12 bold:NO]; header.frame=NSMakeRect(0,top,wide,38);header.textColor=snapshot.error[0]?NSColor.systemRedColor:NSColor.secondaryLabelColor;[_localRows addSubview:header];
    if (!_nemotronBits) {
        _nemotronBits = ascolto_nemotron_bits(snapshot.selected);
        if (!_nemotronBits) _nemotronBits = 8;
    }
    int row = 0;
    for (int i=0;i<ASCOLTO_LOCAL_MODEL_COUNT;i++) {
        ascolto_model_snapshot_t* model=&snapshot.models[i];
        int bits = ascolto_nemotron_bits(model->id);
        if (bits && bits != _nemotronBits) continue;
        if (!model->id[0]) continue;
        CGFloat y=top-90-row++*88-(bits?42:0);
        NSTextField* name=[self label:bits?@"Nemotron 3.5 Transcribe":@(model->name) size:14 bold:YES];name.frame=NSMakeRect(0,y+58+(bits?42:0),text,24);[_localRows addSubview:name];
        if (bits) {
            NSSegmentedControl* precision=[NSSegmentedControl segmentedControlWithLabels:@[@"8 bit", @"16 bit"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectNemotronBits:)];
            precision.identifier=@"nemotronPrecision"; precision.accessibilityLabel=@"Nemotron weight precision";
            precision.frame=NSMakeRect(0,y+64,260,28);
            const int choices[]={8,16};
            for(int segment=0;segment<2;segment++) {
                [precision setTag:choices[segment] forSegment:segment];
                if(choices[segment]==bits) precision.selectedSegment=segment;
                for(int variant=0;variant<ASCOLTO_LOCAL_MODEL_COUNT;variant++) {
                    const ascolto_model_snapshot_t* item=&snapshot.models[variant];
                    if(ascolto_nemotron_bits(item->id)!=choices[segment]) continue;
                    NSString* state=item->selected?@"Selected":item->state==ASCOLTO_MODEL_READY?@"Downloaded":item->state==ASCOLTO_MODEL_DOWNLOADING?@"Downloading":item->state==ASCOLTO_MODEL_VERIFYING?@"Preparing / verifying":item->state==ASCOLTO_MODEL_ERROR?@"Needs attention":@"Not ready";
                    [precision setToolTip:[NSString stringWithFormat:@"%@ · %@",@(item->name),state] forSegment:segment];
                }
            }
            [_localRows addSubview:precision];
        }
        NSTextField* description=[self label:@(model->description) size:12 bold:NO];description.frame=NSMakeRect(0,y+30,text,30);description.textColor=NSColor.secondaryLabelColor;[_localRows addSubview:description];
        NSString* detail;
        if (model->state==ASCOLTO_MODEL_DOWNLOADING) detail=[NSString stringWithFormat:@"Downloading %.1f / %.1f MB",model->transferred/1e6,model->bytes/1e6];
        else if (model->state==ASCOLTO_MODEL_VERIFYING) detail=model->message[0]?@(model->message):@"Verifying download…";
        else if (model->state==ASCOLTO_MODEL_CHECKING) detail=@"Checking model files…";
        else if (model->message[0]) detail=@(model->message);
        else detail=model->state==ASCOLTO_MODEL_READY?@"Downloaded · verified":model->state==ASCOLTO_MODEL_MISSING?@"Not downloaded":@(model->hint);
        if(model->bytes && (model->state==ASCOLTO_MODEL_MISSING || model->state==ASCOLTO_MODEL_READY)) detail=[NSString stringWithFormat:@"%@ · %@ · %.1f MB download",detail,@(model->hint),model->bytes/1e6];
        if(i==2 && model->selected)detail=[detail stringByAppendingString:@" · Automatic language; keyword prompts unavailable"];
        if(model->selected)detail=[@"Selected · " stringByAppendingString:detail];
        NSTextField* state=[self label:detail size:11 bold:NO];state.frame=NSMakeRect(0,y+5,text,27);[_localRows addSubview:state];
        if(model->state==ASCOLTO_MODEL_DOWNLOADING){NSProgressIndicator* progress=[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0,y+1,text,5)];progress.indeterminate=NO;progress.maxValue=model->bytes;progress.doubleValue=model->transferred;[_localRows addSubview:progress];}
        NSString* action;NSString* title;
        if(model->state==ASCOLTO_MODEL_INCLUDED || model->state==ASCOLTO_MODEL_READY){action=@"use";title=model->selected?@"Selected":snapshot.active[0]?@"Use next session":@"Use model";}
        else if(model->state==ASCOLTO_MODEL_DOWNLOADING || model->state==ASCOLTO_MODEL_VERIFYING){action=@"cancel";title=@"Cancel";}
        else {action=@"download";title=model->state==ASCOLTO_MODEL_ERROR?@"Retry download":@"Download";}
        AscoltoButton* button=[AscoltoButton title:title style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];button.identifier=[NSString stringWithFormat:@"%@:%s",action,model->id];button.frame=NSMakeRect(wide-155,y+46,155,30);button.enabled=![_options()[@"busy"] boolValue] && (!model->selected || ![action isEqual:@"use"]) && model->state!=ASCOLTO_MODEL_CHECKING && model->state!=ASCOLTO_MODEL_UNSUPPORTED;
        if([action isEqual:@"cancel"])button.enabled=YES;
        button.accessibilityLabel=[NSString stringWithFormat:@"%@: %@",title,@(model->name)];
        [_localRows addSubview:button];
        if(i && !model->selected && !model->active && (model->state==ASCOLTO_MODEL_READY || model->state==ASCOLTO_MODEL_ERROR)){AscoltoButton* remove=[AscoltoButton title:@"Remove…" style:AscoltoButtonStylePlain target:self action:@selector(localModelAction:)];remove.identifier=[@"remove:" stringByAppendingString:@(model->id)];remove.accessibilityLabel=[NSString stringWithFormat:@"Remove %@",@(model->name)];remove.frame=NSMakeRect(wide-155,y+10,155,28);remove.enabled=![_options()[@"busy"] boolValue];[_localRows addSubview:remove];}
    }
    _renderingLocal = NO;
}
- (void)localModelAction:(NSButton*)sender {
    NSArray* parts=[sender.identifier componentsSeparatedByString:@":"];if(parts.count!=2)return;
    NSString* action=parts[0];NSString* model=parts[1];
    ascolto_local_models_t* manager=[self localModels];if(!manager)return;
    if([action isEqual:@"cancel"]){ascolto_local_models_cancel(manager,model.UTF8String);return;}
    void (^perform)(NSString*, NSString*) = _options()[@"localModelAction"];
    if (perform) perform(action, model);

}
- (void)showLocalComparison:(id)sender {
    (void)sender;
    NSAlert* alert=[[NSAlert alloc] init];alert.messageText=@"Local model comparison";
    alert.informativeText=@"These descriptions summarize a small Italian call sample against an automatic cloud reference, not human ground truth or certified accuracy. Whisper is in the same model family as the reference. Processing delay, recognition agreement and memory use are different measurements. Whistle is the included lightweight baseline; Whisper had the closest reference agreement, Parakeet had very low processing delay, and Qwen used more memory. Language and custom keywords depend on the selected engine; Parakeet detects language automatically.";
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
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
    if ([_provider isEqual:@"opencode-go"]) {
        NSAlert* alert = [[NSAlert alloc] init]; alert.messageText = @"Use OpenCode Go for call recaps?";
        alert.informativeText = @"Go is intended for coding agents. Confirm provider support before using it for call recaps. Ascolto identifies itself as a call recap app.";
        [alert addButtonWithTitle:@"Use for recaps"]; [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
    }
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
- (void)disconnectProvider:(id)sender {
    (void)sender;
    NSAlert* alert = [[NSAlert alloc] init]; alert.messageText = @"Disconnect this provider?";
    alert.informativeText = @"This removes the local credential and turns off its automatic recaps. Transcripts and audio archives are kept.";
    [alert addButtonWithTitle:@"Disconnect"]; [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] == NSAlertFirstButtonReturn) [self request:@{@"action": @"disconnect", @"provider": _provider}];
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
            if ([result[@"ok"] boolValue]) {
                NSString* openPath=result[@"result"][@"open_path"];if([openPath isKindOfClass:NSString.class])[[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:openPath]];
                if(!strongSelf.settings && !strongSelf.userNavigated){NSString* saved=result[@"settings"][@"settings_section"];if([@[@"Activity & diagnostics",@"Advanced",@"General",@"Permissions",@"AI providers",@"Transcription",@"Live translation",@"Recording"] containsObject:saved]){strongSelf.category=[saved isEqual:@"Activity & diagnostics"]?@"Advanced":saved;strongSelf.advancedPage=[saved isEqual:@"Activity & diagnostics"]?saved:nil;}}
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
    if ([_advancedPage isEqual:@"Activity & diagnostics"]) [self configureActivity];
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
    [_activity cancelLocalPreparation];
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
    [self configureActivity];
    [self buildPage];
    [self presentMainWindow];
    [_activity showActivity];
}
- (void)configureActivity {
    NSDictionary* values=_options();
    __weak AscoltoSettingsWindow* weakSelf=self;
    [_activity configureLocalModels:[values[@"localModels"] pointerValue] fixture:values[@"localModelsFixture"] languageMenu:values[@"languageMenu"] manageModels:^{
        AscoltoSettingsWindow* owner=weakSelf; if(!owner) return;
        owner.category=@"Transcription"; owner.transcriptionTab=0; owner.userNavigated=YES;
        [owner buildPage];
        if(!owner.busy) [owner request:@{@"action":@"section",@"section":@"Transcription"}];
    }];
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
    _archiveLocation.stringValue = display_path(values[@"output"]);
    [self.sidebar setNeedsDisplay:YES];
    [self.page setNeedsDisplay:YES];
    [self refreshShellBadge];
    if (_calls && [self callsCategory]) [_calls refreshSetup];
    _monitoring.state = [values[@"automatic"] boolValue]; _saveAudio.state = [values[@"saveAudio"] boolValue];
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
        NSString* status = granted ? ASTR(@"Granted") : required ? ASTR(@"Missing") : ASTR(@"Inactive");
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
        button.hidden = granted;
        button.enabled = enabled;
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
