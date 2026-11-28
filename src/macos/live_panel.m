#import "live_panel.h"
#import "theme.h"
#import "strings.h"

#include <time.h>

/* One parsed line of the live transcript surface. The runtime writes
 * "[MM:SS] Altri · en" followed by the original and an optional "→" translation. */
@interface AscoltoLiveTurn : NSObject
@property (nonatomic, copy) NSString* time;
@property (nonatomic, copy) NSString* speaker;
@property (nonatomic, copy) NSString* language;
@property (nonatomic, copy) NSString* original;
@property (nonatomic, copy) NSString* translation;
@end
@implementation AscoltoLiveTurn
@end

static NSString* live_trimmed(NSString* text) {
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSArray<AscoltoLiveTurn*>* ascolto_parse_live_turns(NSString* text) {
    NSMutableArray<AscoltoLiveTurn*>* turns = [NSMutableArray array];
    for (NSString* block in [text ?: @"" componentsSeparatedByString:@"\n\n"]) {
        NSArray<NSString*>* lines = [block componentsSeparatedByString:@"\n"];
        if (!lines.count) continue;
        NSString* header = lines.firstObject;
        if (![header hasPrefix:@"["]) continue;
        AscoltoLiveTurn* turn = [AscoltoLiveTurn new];
        NSRange close = [header rangeOfString:@"]"];
        if (close.location != NSNotFound) {
            turn.time = live_trimmed([header substringWithRange:NSMakeRange(1, close.location - 1)]);
            NSString* rest = live_trimmed([header substringFromIndex:close.location + 1]);
            NSRange arrow = [rest rangeOfString:@"→"];
            /* Keep the speaker apart from the detected language after "·". */
            NSString* who = arrow.location == NSNotFound ? rest : [rest substringToIndex:arrow.location];
            NSArray<NSString*>* parts = [who componentsSeparatedByString:@"·"];
            turn.speaker = live_trimmed(parts.firstObject);
            if (parts.count > 1) turn.language = live_trimmed(parts[1]);
            if (arrow.location != NSNotFound)
                turn.language = live_trimmed([rest substringFromIndex:arrow.location + 1]);
        }
        NSMutableArray<NSString*>* body = [NSMutableArray array];
        for (NSUInteger index = 1; index < lines.count; index++) {
            NSString* line = lines[index];
            if ([line hasPrefix:@"→"]) {
                turn.translation = live_trimmed([line substringFromIndex:1]);
            } else if (line.length) {
                [body addObject:line];
            }
        }
        turn.original = [body componentsJoinedByString:@" "];
        [turns addObject:turn];
    }
    return turns;
}

void ascolto_live_last_pair(ascolto_live_app_t* app, NSString** original,
                            NSString** translation, NSString** status) {
    char text[16384] = {0};
    char state[128] = {0};
    ascolto_live_app_copy_live_state(app, text, sizeof(text), state, sizeof(state), NULL, NULL);
    if (status) *status = state[0] ? [NSString stringWithUTF8String:state] : nil;
    AscoltoLiveTurn* last = ascolto_parse_live_turns(text[0] ? [NSString stringWithUTF8String:text] : nil).lastObject;
    if (original) *original = last.original;
    if (translation) *translation = last.translation;
}

static NSString* ascolto_language_name(NSString* code) {
    NSString* value = live_trimmed(code).lowercaseString;
    if (value.length > 2) value = [value substringToIndex:2];
    if ([value isEqual:@"en"]) return ASTR(@"English");
    if ([value isEqual:@"it"]) return ASTR(@"Italian");
    if ([value isEqual:@"de"]) return ASTR(@"German");
    if ([value isEqual:@"fr"]) return ASTR(@"French");
    if ([value isEqual:@"es"]) return ASTR(@"Spanish");
    if ([value isEqual:@"nl"]) return ASTR(@"Dutch");
    if ([value isEqual:@"pl"]) return ASTR(@"Polish");
    if (value.length == 0 || [value isEqual:@"au"]) return ASTR(@"Auto");
    return value.uppercaseString;
}

/* Panel surfaces keep the tokens from the v2 design board, which differ from
 * the shared window tokens only in the light appearance. */
static NSColor* live_color(NSInteger light, NSInteger dark) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor*(NSAppearance* appearance) {
        BOOL isDark = [appearance.name isEqual:NSAppearanceNameDarkAqua] ||
                      [appearance.name isEqual:NSAppearanceNameVibrantDark];
        NSInteger rgb = isDark ? dark : light;
        return [NSColor colorWithSRGBRed:(CGFloat)((rgb >> 16) & 0xff) / 255.0
                                   green:(CGFloat)((rgb >> 8) & 0xff) / 255.0
                                    blue:(CGFloat)(rgb & 0xff) / 255.0
                                   alpha:1.0];
    }];
}

static NSColor* live_surface(void) { return live_color(0xFFFFFF, 0x12211B); }
static NSColor* live_highlight(void) { return live_color(0xEDF1EA, 0x1A2B23); }
static NSColor* live_control(void) { return live_color(0xECEDE5, 0x22342B); }

/* Soft separator: full strength in the middle, feathered towards the edges. */
@interface AscoltoLiveRule : NSView
@end
@implementation AscoltoLiveRule
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSColor* rule = AscoltoTheme.rule;
    CGFloat locations[] = {0.0, 0.02, 0.176, 0.824, 0.98, 1.0};
    NSGradient* gradient = [[NSGradient alloc] initWithColors:@[
        [rule colorWithAlphaComponent:0.0], [rule colorWithAlphaComponent:0.55], rule, rule,
        [rule colorWithAlphaComponent:0.55], [rule colorWithAlphaComponent:0.0]]
                                                   atLocations:locations
                                                    colorSpace:NSColorSpace.sRGBColorSpace];
    [gradient drawInRect:self.bounds angle:0];
}
@end

/* Flipped canvas so the panel reads top-down like the design board. */
@interface AscoltoLiveContent : NSView
@end
@implementation AscoltoLiveContent
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [live_surface() setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
}
@end

@interface AscoltoLiveDocument : NSView
@end
@implementation AscoltoLiveDocument
- (BOOL)isFlipped { return YES; }
@end

/* Borderless button that can carry a quiet fill and a round outline. */
@interface AscoltoPanelButton : NSButton
@property (nonatomic, strong) NSColor* fillColor;
@property (nonatomic, strong) NSColor* strokeColor;
@property (nonatomic, assign) CGFloat strokeWidth;
@property (nonatomic, assign) CGFloat cornerRadius;
@end
@implementation AscoltoPanelButton
- (void)drawRect:(NSRect)dirtyRect {
    NSRect bounds = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:bounds
                                                         xRadius:self.cornerRadius
                                                         yRadius:self.cornerRadius];
    if (self.fillColor) {
        [self.fillColor setFill];
        [path fill];
    }
    if (self.strokeColor && self.strokeWidth > 0) {
        [self.strokeColor setStroke];
        path.lineWidth = self.strokeWidth;
        [path stroke];
    }
    [super drawRect:dirtyRect];
}
@end

/* Missing language pack: the translation symbol with a quiet slash on top. */
@interface AscoltoMissingLanguageSlash : NSView
@end
@implementation AscoltoMissingLanguageSlash
- (NSView*)hitTest:(NSPoint)point { (void)point; return nil; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* slash = [NSBezierPath bezierPath];
    [slash moveToPoint:NSMakePoint(NSMinX(self.bounds), NSMinY(self.bounds))];
    [slash lineToPoint:NSMakePoint(NSMaxX(self.bounds), NSMaxY(self.bounds))];
    slash.lineWidth = 1.8;
    slash.lineCapStyle = NSLineCapStyleRound;
    [[AscoltoTheme toneInk:AscoltoToneOptional] setStroke];
    [slash stroke];
}
@end

@interface AscoltoLiveWaveformView : NSView
@end
@implementation AscoltoLiveWaveformView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [self.widthAnchor constraintEqualToConstant:90].active = YES;
    [self.heightAnchor constraintEqualToConstant:52].active = YES;
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGFloat heights[] = {10, 20, 34, 52, 30, 44, 18, 26};
    NSInteger count = (NSInteger)(sizeof(heights) / sizeof(heights[0]));
    CGFloat width = 5, spacing = 12;
    CGFloat total = (count - 1) * spacing + width;
    CGFloat x = (NSWidth(self.bounds) - total) / 2;
    [[AscoltoTheme accent] setFill];
    for (NSInteger index = 0; index < count; index++) {
        CGFloat height = heights[index];
        NSRect bar = NSMakeRect(x + index * spacing, (NSHeight(self.bounds) - height) / 2, width, height);
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:2.5 yRadius:2.5] fill];
    }
}
@end

@interface AscoltoLiveTurnView : NSView
@property (nonatomic, assign) BOOL highlighted;
@end
@implementation AscoltoLiveTurnView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    if (!self.highlighted) return;
    [live_highlight() setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:10 yRadius:10] fill];
}
@end

static void live_panel_configure(AscoltoPanelButton* button, NSString* symbol, NSString* title,
                                 id target, SEL action, NSString* label) {
    button.bordered = NO;
    button.focusRingType = NSFocusRingTypeNone;
    button.refusesFirstResponder = YES;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.target = target;
    button.action = action;
    button.imageScaling = NSImageScaleProportionallyDown;
    if (symbol.length) {
        button.image = [AscoltoTheme symbolNamed:symbol pointSize:13 weight:NSFontWeightSemibold];
        button.imagePosition = title.length ? NSImageLeft : NSImageOnly;
        button.contentTintColor = AscoltoTheme.muted;
    }
    if (title.length) {
        NSMutableParagraphStyle* centred = [[NSMutableParagraphStyle alloc] init];
        centred.alignment = NSTextAlignmentCenter;
        button.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: AscoltoTheme.ink,
            NSParagraphStyleAttributeName: centred}];
    }
    button.toolTip = label;
    [button setAccessibilityLabel:label];
}

@interface AscoltoLivePanel () <NSWindowDelegate>
@property (nonatomic, assign) ascolto_live_app_t* app;
@property (nonatomic, strong) NSView* header;
@property (nonatomic, strong) NSView* footer;
@property (nonatomic, strong) NSScrollView* scroll;
@property (nonatomic, strong) NSStackView* turns;
@property (nonatomic, strong) NSView* emptyState;
@property (nonatomic, strong) NSTextField* stateLabel;
@property (nonatomic, strong) NSTextField* directionLabel;
@property (nonatomic, strong) AscoltoFillView* statusDot;
@property (nonatomic, strong) AscoltoPanelButton* languageButton;
@property (nonatomic, strong) AscoltoPanelButton* sizeButton;
@property (nonatomic, strong) AscoltoPanelButton* closeButton;
@property (nonatomic, strong) AscoltoPanelButton* pauseButton;
@property (nonatomic, strong) AscoltoPanelButton* stopButton;
@property (nonatomic, strong) NSLayoutConstraint* stopWidth;
@property (nonatomic, strong) NSTextField* footerStatus;
@property (nonatomic, strong) AscoltoPanelButton* backToLive;
@property (nonatomic, assign) NSInteger renderedTurns;
@property (nonatomic, assign) BOOL renderedLanguageMissing;
@property (nonatomic, assign) BOOL languageMissing;
@property (nonatomic, assign) BOOL following;
@property (nonatomic, assign) BOOL stopConfirming;
@property (nonatomic, assign) BOOL adjustingScroll;
@property (nonatomic, assign) BOOL positioned;
@property (nonatomic, assign) CGFloat textSize;
@end

@implementation AscoltoLivePanel

- (CGFloat)textSizeForIndex:(NSInteger)index {
    return index == 0 ? 14 : index == 2 ? 18 : 16;
}

- (NSInteger)storedTextSizeIndex {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelTextSize"];
    if (!stored) return 1;
    return MIN(MAX([stored integerValue], 0), 2);
}

- (instancetype)initWithApp:(ascolto_live_app_t*)app {
    self = [super init];
    if (!self) return nil;
    _app = app;
    _textSize = [self textSizeForIndex:[self storedTextSizeIndex]];
    _renderedTurns = -1;
    _following = YES;

    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 560)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                  NSWindowStyleMaskResizable | NSWindowStyleMaskNonactivatingPanel |
                                                  NSWindowStyleMaskFullSizeContentView
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.title = ASTR(@"Live translation");
    _panel.titleVisibility = NSWindowTitleHidden;
    _panel.titlebarAppearsTransparent = YES;
    _panel.movableByWindowBackground = YES;
    _panel.level = NSFloatingWindowLevel;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary;
    _panel.hidesOnDeactivate = NO;
    _panel.becomesKeyOnlyIfNeeded = YES;
    _panel.releasedWhenClosed = NO;
    _panel.delegate = self;
    _panel.contentMinSize = NSMakeSize(360, 420);
    _panel.sharingType = [NSUserDefaults.standardUserDefaults boolForKey:@"livePanelHideOnShare"]
        ? NSWindowSharingNone : NSWindowSharingReadOnly;
    for (NSNumber* kind in @[@(NSWindowCloseButton), @(NSWindowMiniaturizeButton), @(NSWindowZoomButton)])
        [_panel standardWindowButton:(NSWindowButton)kind.integerValue].hidden = YES;

    NSView* content = [[AscoltoLiveContent alloc] initWithFrame:NSMakeRect(0, 0, 420, 560)];
    _panel.contentView = content;

    /* Header: drag handle, state, direction, missing language, size, close. */
    NSView* header = [[NSView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    _header = header;
    [content addSubview:header];

    AscoltoFillView* drag = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    drag.fillColor = AscoltoTheme.rule;
    drag.cornerRadius = 2;
    drag.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:drag];

    AscoltoFillView* dot = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    dot.fillColor = AscoltoTheme.muted;
    dot.cornerRadius = 5;
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    _statusDot = dot;
    [header addSubview:dot];

    _stateLabel = [AscoltoTheme label:ASTR(@"Waiting") font:[AscoltoTheme semiboldFontOfSize:14] color:AscoltoTheme.ink];
    _stateLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _stateLabel.identifier = @"liveState";
    [header addSubview:_stateLabel];

    _directionLabel = [AscoltoTheme label:@"" font:[NSFont systemFontOfSize:11] color:AscoltoTheme.muted];
    _directionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _directionLabel.identifier = @"liveDirection";
    [header addSubview:_directionLabel];

    _closeButton = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_closeButton, @"xmark", nil, self, @selector(closePanel:), ASTR(@"Close"));
    _closeButton.image = [AscoltoTheme symbolNamed:@"xmark" pointSize:17 weight:NSFontWeightRegular];
    _closeButton.identifier = @"liveClose";
    [header addSubview:_closeButton];

    _sizeButton = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_sizeButton, nil, @"Aa", self, @selector(cycleTextSize:), ASTR(@"Text size"));
    _sizeButton.fillColor = live_control();
    _sizeButton.cornerRadius = 9;
    _sizeButton.identifier = @"liveSize";
    [header addSubview:_sizeButton];

    AscoltoPanelButton* language = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(language, @"translate", nil, self, @selector(openLanguageSettings:),
                         ASTR(@"Open live translation settings"));
    language.image = [AscoltoTheme symbolNamed:@"translate" pointSize:15 weight:NSFontWeightRegular];
    language.fillColor = [AscoltoTheme toneFill:AscoltoToneOptional];
    language.contentTintColor = [AscoltoTheme toneInk:AscoltoToneOptional];
    language.cornerRadius = 9;
    language.hidden = YES;
    language.identifier = @"liveLanguage";
    _languageButton = language;

    AscoltoMissingLanguageSlash* slash = [[AscoltoMissingLanguageSlash alloc] initWithFrame:NSZeroRect];
    slash.translatesAutoresizingMaskIntoConstraints = NO;
    [language addSubview:slash];
    [header addSubview:language];

    NSView* headerRule = [[AscoltoLiveRule alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    headerRule.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:headerRule];

    /* Turns scroll from below the header to above the footer. */
    _scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.drawsBackground = NO;
    _scroll.borderType = NSNoBorder;
    _scroll.contentView.postsBoundsChangedNotifications = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(clipBoundsChanged:)
                                                 name:NSViewBoundsDidChangeNotification
                                               object:_scroll.contentView];
    NSView* document = [[AscoltoLiveDocument alloc] initWithFrame:NSMakeRect(0, 0, 420, 100)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    _turns = [[NSStackView alloc] initWithFrame:NSZeroRect];
    _turns.orientation = NSUserInterfaceLayoutOrientationVertical;
    _turns.alignment = NSLayoutAttributeLeading;
    _turns.spacing = 6;
    _turns.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:_turns];
    _scroll.documentView = document;
    [content addSubview:_scroll];

    /* Waiting state: waveform and the approved copy. */
    NSView* empty = [[NSView alloc] initWithFrame:NSZeroRect];
    empty.translatesAutoresizingMaskIntoConstraints = NO;
    _emptyState = empty;
    AscoltoLiveWaveformView* waveform = [[AscoltoLiveWaveformView alloc] initWithFrame:NSZeroRect];
    NSTextField* emptyTitle = [AscoltoTheme label:ASTR(@"Waiting for someone to speak") font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    emptyTitle.alignment = NSTextAlignmentCenter;
    NSTextField* emptyNote = [AscoltoTheme label:ASTR(@"The translation appears here, phrase by phrase.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    emptyNote.alignment = NSTextAlignmentCenter;
    NSStackView* emptyStack = [NSStackView stackViewWithViews:@[waveform, emptyTitle, emptyNote]];
    emptyStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    emptyStack.alignment = NSLayoutAttributeCenterX;
    emptyStack.spacing = 8;
    [emptyStack setCustomSpacing:18 afterView:waveform];
    emptyStack.translatesAutoresizingMaskIntoConstraints = NO;
    [empty addSubview:emptyStack];
    [content addSubview:empty];

    /* Return to live floats over the scroll area. */
    NSString* backTitle = [@"↓ " stringByAppendingString:ASTR(@"Back to live")];
    _backToLive = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_backToLive, nil, backTitle, self, @selector(backToLive:), ASTR(@"Back to live"));
    _backToLive.fillColor = AscoltoTheme.primaryButton;
    _backToLive.cornerRadius = 16;
    _backToLive.attributedTitle = [[NSAttributedString alloc] initWithString:backTitle attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: NSColor.whiteColor}];
    _backToLive.hidden = YES;
    _backToLive.identifier = @"liveBack";
    [content addSubview:_backToLive];

    /* Footer: pause and confirmed stop, away from close. */
    NSView* footer = [[NSView alloc] initWithFrame:NSZeroRect];
    footer.translatesAutoresizingMaskIntoConstraints = NO;
    _footer = footer;
    [content addSubview:footer];

    NSView* footerRule = [[AscoltoLiveRule alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    footerRule.translatesAutoresizingMaskIntoConstraints = NO;
    [footer addSubview:footerRule];

    _pauseButton = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_pauseButton, @"pause.fill", nil, self, @selector(togglePauseAction:), ASTR(@"Pause"));
    _pauseButton.fillColor = nil;
    _pauseButton.strokeColor = live_color(0xF7E1DF, 0x362823);
    _pauseButton.strokeWidth = 1.5;
    _pauseButton.cornerRadius = 18;
    _pauseButton.contentTintColor = [AscoltoTheme toneInk:AscoltoToneRequired];
    _pauseButton.identifier = @"livePause";
    [footer addSubview:_pauseButton];

    _stopButton = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_stopButton, @"stop.fill", nil, self, @selector(stopAction:), ASTR(@"Stop"));
    _stopButton.fillColor = [AscoltoTheme toneInk:AscoltoToneRequired];
    _stopButton.cornerRadius = 17;
    _stopButton.contentTintColor = NSColor.whiteColor;
    _stopButton.identifier = @"liveStop";
    [footer addSubview:_stopButton];

    _footerStatus = [AscoltoTheme label:ASTR(@"Excluded from screen sharing when possible")
                                   font:[NSFont systemFontOfSize:11] color:AscoltoTheme.muted];
    _footerStatus.alignment = NSTextAlignmentRight;
    _footerStatus.maximumNumberOfLines = 2;
    _footerStatus.translatesAutoresizingMaskIntoConstraints = NO;
    _footerStatus.identifier = @"liveFooter";
    [footer addSubview:_footerStatus];

    [NSLayoutConstraint activateConstraints:@[
        [header.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [header.topAnchor constraintEqualToAnchor:content.topAnchor],
        [header.heightAnchor constraintEqualToConstant:77],
        [drag.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [drag.topAnchor constraintEqualToAnchor:header.topAnchor constant:8],
        [drag.widthAnchor constraintEqualToConstant:36],
        [drag.heightAnchor constraintEqualToConstant:4],
        [dot.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:21],
        [dot.centerYAnchor constraintEqualToAnchor:_stateLabel.centerYAnchor],
        [dot.widthAnchor constraintEqualToConstant:10],
        [dot.heightAnchor constraintEqualToConstant:10],
        [_stateLabel.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:9],
        [_stateLabel.topAnchor constraintEqualToAnchor:header.topAnchor constant:31],
        [_stateLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_sizeButton.leadingAnchor constant:-8],
        [_directionLabel.leadingAnchor constraintEqualToAnchor:_stateLabel.leadingAnchor],
        [_directionLabel.topAnchor constraintEqualToAnchor:_stateLabel.bottomAnchor constant:3],
        [_directionLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_sizeButton.leadingAnchor constant:-8],
        [_closeButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-14],
        [_closeButton.centerYAnchor constraintEqualToAnchor:_stateLabel.centerYAnchor constant:2],
        [_closeButton.widthAnchor constraintEqualToConstant:26],
        [_closeButton.heightAnchor constraintEqualToConstant:26],
        [_sizeButton.trailingAnchor constraintEqualToAnchor:_closeButton.leadingAnchor constant:-8],
        [_sizeButton.centerYAnchor constraintEqualToAnchor:_closeButton.centerYAnchor],
        [_sizeButton.widthAnchor constraintEqualToConstant:34],
        [_sizeButton.heightAnchor constraintEqualToConstant:28],
        [_languageButton.trailingAnchor constraintEqualToAnchor:_sizeButton.leadingAnchor constant:-8],
        [_languageButton.centerYAnchor constraintEqualToAnchor:_sizeButton.centerYAnchor],
        [_languageButton.widthAnchor constraintEqualToConstant:32],
        [_languageButton.heightAnchor constraintEqualToConstant:28],
        [slash.centerXAnchor constraintEqualToAnchor:_languageButton.centerXAnchor],
        [slash.centerYAnchor constraintEqualToAnchor:_languageButton.centerYAnchor],
        [slash.widthAnchor constraintEqualToConstant:20],
        [slash.heightAnchor constraintEqualToConstant:20],
        [headerRule.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [headerRule.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [headerRule.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
        [headerRule.heightAnchor constraintEqualToConstant:1],
        [_scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [_scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:footer.topAnchor],
        [_turns.leadingAnchor constraintEqualToAnchor:document.leadingAnchor constant:8],
        [_turns.trailingAnchor constraintEqualToAnchor:document.trailingAnchor constant:-8],
        [_turns.topAnchor constraintEqualToAnchor:document.topAnchor constant:13],
        [_turns.bottomAnchor constraintEqualToAnchor:document.bottomAnchor constant:-12],
        [document.widthAnchor constraintEqualToAnchor:_scroll.contentView.widthAnchor],
        [empty.centerXAnchor constraintEqualToAnchor:_scroll.centerXAnchor],
        [empty.centerYAnchor constraintEqualToAnchor:_scroll.centerYAnchor constant:-17],
        [empty.widthAnchor constraintLessThanOrEqualToAnchor:_scroll.widthAnchor constant:-48],
        [emptyStack.centerXAnchor constraintEqualToAnchor:empty.centerXAnchor],
        [emptyStack.topAnchor constraintEqualToAnchor:empty.topAnchor],
        [emptyStack.bottomAnchor constraintEqualToAnchor:empty.bottomAnchor],
        [emptyStack.leadingAnchor constraintGreaterThanOrEqualToAnchor:empty.leadingAnchor],
        [emptyStack.trailingAnchor constraintLessThanOrEqualToAnchor:empty.trailingAnchor],
        [_backToLive.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [_backToLive.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-15],
        [_backToLive.heightAnchor constraintEqualToConstant:32],
        [_backToLive.widthAnchor constraintEqualToConstant:158],
        [footer.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [footer.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [footer.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [footer.heightAnchor constraintEqualToConstant:64],
        [footerRule.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor],
        [footerRule.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor],
        [footerRule.topAnchor constraintEqualToAnchor:footer.topAnchor],
        [footerRule.heightAnchor constraintEqualToConstant:1],
        [_pauseButton.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:18],
        [_pauseButton.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
        [_pauseButton.widthAnchor constraintEqualToConstant:36],
        [_pauseButton.heightAnchor constraintEqualToConstant:36],
        [_stopButton.leadingAnchor constraintEqualToAnchor:_pauseButton.trailingAnchor constant:7],
        [_stopButton.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
        [_stopButton.heightAnchor constraintEqualToConstant:34],
        [_footerStatus.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor constant:-22],
        [_footerStatus.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
        [_footerStatus.leadingAnchor constraintGreaterThanOrEqualToAnchor:_stopButton.trailingAnchor constant:10],
    ]];
    _stopWidth = [_stopButton.widthAnchor constraintEqualToConstant:34];
    _stopWidth.active = YES;
    [self updateFooter];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)show {
    if (!_positioned) {
        [_panel center];
        _positioned = YES;
    }
    _following = YES;
    _stopConfirming = NO;
    /* orderFrontRegardless never makes the panel key: the call app keeps focus. */
    [_panel orderFrontRegardless];
    [self refresh];
    [self scrollToBottom];
}

- (void)hide {
    _stopConfirming = NO;
    [self updateFooter];
    [_panel orderOut:nil];
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    _stopConfirming = NO;
    [self updateFooter];
}

- (void)closePanel:(id)sender {
    (void)sender;
    [self hide];
}

- (void)cycleTextSize:(id)sender {
    (void)sender;
    NSInteger index = ([self storedTextSizeIndex] + 1) % 3;
    [NSUserDefaults.standardUserDefaults setInteger:index forKey:@"livePanelTextSize"];
    _textSize = [self textSizeForIndex:index];
    _renderedTurns = -1;
    [self refresh];
}

- (void)openLanguageSettings:(id)sender {
    (void)sender;
    if (self.openLiveSettings) self.openLiveSettings();
}

- (void)togglePauseAction:(id)sender {
    (void)sender;
    if (self.togglePause) self.togglePause();
}

- (void)stopAction:(id)sender {
    (void)sender;
    if (!_stopConfirming) {
        _stopConfirming = YES;
        [self updateFooter];
        return;
    }
    _stopConfirming = NO;
    [self updateFooter];
    if (self.stopRecording) self.stopRecording();
}

- (void)backToLive:(id)sender {
    (void)sender;
    _following = YES;
    _backToLive.hidden = YES;
    [self scrollToBottom];
}

- (void)updateFooter {
    _footerStatus.stringValue = _stopConfirming ? ASTR(@"Click to confirm")
        : ASTR(@"Excluded from screen sharing when possible");
    [_footerStatus setAccessibilityLabel:_footerStatus.stringValue];
    if (_stopConfirming) {
        _stopWidth.constant = 102;
        _stopButton.cornerRadius = 17;
        _stopButton.imagePosition = NSImageLeft;
        _stopButton.imageHugsTitle = YES;
        _stopButton.image = [AscoltoTheme symbolNamed:@"stop.fill" pointSize:11 weight:NSFontWeightSemibold];
        /* A thin space keeps the square clear of the label, as in the design. */
        NSString* confirm = [@"\u2009" stringByAppendingString:ASTR(@"End?")];
        _stopButton.attributedTitle = [[NSAttributedString alloc] initWithString:confirm attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: NSColor.whiteColor}];
        _stopButton.contentTintColor = NSColor.whiteColor;
    } else {
        _stopWidth.constant = 34;
        _stopButton.cornerRadius = 17;
        _stopButton.imagePosition = NSImageOnly;
        _stopButton.image = [AscoltoTheme symbolNamed:@"stop.fill" pointSize:12 weight:NSFontWeightBold];
        _stopButton.attributedTitle = [[NSAttributedString alloc] initWithString:@""];
        _stopButton.contentTintColor = NSColor.whiteColor;
    }
}

- (void)refreshPauseButton:(const ascolto_live_snapshot_t*)snapshot {
    BOOL paused = snapshot->config.paused;
    _pauseButton.image = [AscoltoTheme symbolNamed:(paused ? @"play.fill" : @"pause.fill")
                                           pointSize:17 weight:NSFontWeightRegular];
    NSString* label = paused ? ASTR(@"Continue") : ASTR(@"Pause");
    _pauseButton.toolTip = label;
    [_pauseButton setAccessibilityLabel:label];
}

- (NSString*)stateTextForSnapshot:(const ascolto_live_snapshot_t*)snapshot {
    if (snapshot->state == ASCOLTO_STATE_RECORDING) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double elapsed = snapshot->session_start_s > 0
            ? (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot->session_start_s : 0;
        unsigned long seconds = (unsigned long)MAX(0.0, elapsed);
        NSString* time = [NSString stringWithFormat:@"%02lu:%02lu", seconds / 60, seconds % 60];
        return [NSString stringWithFormat:ASTR(@"Listening · %@"), time];
    }
    if (snapshot->state == ASCOLTO_STATE_PAUSED) return ASTR(@"Paused");
    if (snapshot->state == ASCOLTO_STATE_STOPPING) return ASTR(@"Saving…");
    return ASTR(@"Waiting");
}

- (AscoltoLiveTurnView*)turnView:(AscoltoLiveTurn*)turn highlighted:(BOOL)highlighted {
    AscoltoLiveTurnView* view = [[AscoltoLiveTurnView alloc] initWithFrame:NSZeroRect];
    view.highlighted = highlighted;
    view.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField* speaker = [AscoltoTheme label:(turn.speaker.length ? turn.speaker : ASTR(@"Others"))
                                         font:[AscoltoTheme semiboldFontOfSize:12] color:AscoltoTheme.ink];
    speaker.identifier = @"liveSpeaker";
    NSTextField* time = [AscoltoTheme label:turn.time ?: @"" font:[NSFont systemFontOfSize:14] color:AscoltoTheme.muted];
    NSStackView* head = [NSStackView stackViewWithViews:@[speaker, time]];
    head.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    head.alignment = NSLayoutAttributeCenterY;
    head.spacing = 8;

    NSString* unavailable = ASTR(@"Translation unavailable");
    BOOL translated = !_languageMissing && turn.translation.length &&
                      ![turn.translation isEqualToString:unavailable];
    NSString* primary = translated ? turn.translation : turn.original;
    /* Original only is quieter than a translation, as in the design. */
    NSFont* mainFont = _languageMissing
        ? [NSFont systemFontOfSize:MAX(11, _textSize - 2) weight:NSFontWeightRegular]
        : [NSFont systemFontOfSize:_textSize weight:NSFontWeightSemibold];
    NSTextField* main = [AscoltoTheme label:primary ?: @"" font:mainFont color:AscoltoTheme.ink];
    main.identifier = @"livePrimary";

    NSMutableArray<NSView*>* lines = [NSMutableArray arrayWithObjects:head, main, nil];
    if (translated && turn.original.length) {
        NSTextField* original = [AscoltoTheme label:turn.original font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        original.identifier = @"liveSecondary";
        [lines addObject:original];
    } else if (!translated && !_languageMissing) {
        NSTextField* note = [AscoltoTheme label:unavailable font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        note.identifier = @"liveNote";
        [lines addObject:note];
    }
    NSStackView* stack = [NSStackView stackViewWithViews:lines];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-14],
        [stack.topAnchor constraintEqualToAnchor:view.topAnchor constant:9],
        [stack.bottomAnchor constraintEqualToAnchor:view.bottomAnchor constant:-9],
    ]];
    for (NSView* line in lines) [line.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return view;
}

- (void)renderTurns:(NSArray<AscoltoLiveTurn*>*)turns {
    for (NSView* view in _turns.arrangedSubviews.copy) {
        [_turns removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    for (NSUInteger index = 0; index < turns.count; index++) {
        /* The missing-language view reads original only, without the latest box. */
        BOOL highlighted = !_languageMissing && index + 1 == turns.count;
        AscoltoLiveTurnView* view = [self turnView:turns[index] highlighted:highlighted];
        [_turns addArrangedSubview:view];
        [view.widthAnchor constraintEqualToAnchor:_turns.widthAnchor].active = YES;
    }
}

- (BOOL)isAtBottom {
    NSClipView* clip = _scroll.contentView;
    CGFloat maximum = MAX(0, NSHeight(_scroll.documentView.frame) - NSHeight(clip.bounds));
    return NSMinY(clip.bounds) >= maximum - 2;
}

- (void)scrollToBottom {
    if (!_scroll.documentView) return;
    [_panel.contentView layoutSubtreeIfNeeded];
    NSClipView* clip = _scroll.contentView;
    CGFloat maximum = MAX(0, NSHeight(_scroll.documentView.frame) - NSHeight(clip.bounds));
    _adjustingScroll = YES;
    [clip scrollToPoint:NSMakePoint(NSMinX(clip.bounds), maximum)];
    [_scroll reflectScrolledClipView:clip];
    _adjustingScroll = NO;
}

- (void)clipBoundsChanged:(NSNotification*)notification {
    (void)notification;
    if (_adjustingScroll) return;
    BOOL atBottom = [self isAtBottom];
    _following = atBottom;
    _backToLive.hidden = atBottom;
}

- (void)refresh {
    if (!_app) return;
    char text[16384] = {0};
    bool languageMissing = false;
    ascolto_live_app_copy_live_state(_app, text, sizeof(text), NULL, 0, NULL, &languageMissing);
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);

    _languageMissing = languageMissing;
    NSArray<AscoltoLiveTurn*>* turns = ascolto_parse_live_turns(text[0] ? [NSString stringWithUTF8String:text] : nil);

    _stateLabel.stringValue = [self stateTextForSnapshot:&snapshot];
    _statusDot.fillColor = snapshot.state == ASCOLTO_STATE_RECORDING
        ? [AscoltoTheme toneInk:AscoltoToneRequired] : AscoltoTheme.muted;
    NSString* code = turns.lastObject.language.length ? turns.lastObject.language
        : [NSString stringWithUTF8String:snapshot.config.language];
    NSString* direction = languageMissing ? ASTR(@"Original only")
        : [NSString stringWithFormat:@"%@ → %@", ascolto_language_name(code), ASTR(@"Italian")];
    _directionLabel.stringValue = [direction stringByAppendingString:@" · ⌥⌘L"];
    _languageButton.hidden = !languageMissing;

    if (snapshot.state != ASCOLTO_STATE_RECORDING && _stopConfirming) _stopConfirming = NO;
    [self refreshPauseButton:&snapshot];
    [self updateFooter];

    BOOL rerender = (NSInteger)turns.count != _renderedTurns || languageMissing != _renderedLanguageMissing;
    if (rerender) {
        _renderedTurns = (NSInteger)turns.count;
        _renderedLanguageMissing = languageMissing;
        _adjustingScroll = YES;
        [self renderTurns:turns];
        [_panel.contentView layoutSubtreeIfNeeded];
        if (_following) [self scrollToBottom];
        _adjustingScroll = NO;
    }
    _emptyState.hidden = turns.count > 0;
    _backToLive.hidden = _following;
}

@end
