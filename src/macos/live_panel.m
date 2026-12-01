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
@property (nonatomic) BOOL unavailable;
@end
@implementation AscoltoLiveTurn
@end

/* One occurrence of the search query, in the displayed order: translation
 * first, then the original, as the panel reads. */
@interface AscoltoLiveSearchMatch : NSObject
@property (nonatomic, assign) NSUInteger turnIndex;
@property (nonatomic, copy) NSString* field;
@property (nonatomic, assign) NSRange range;
@end
@implementation AscoltoLiveSearchMatch
@end

/* Search field: the panel is its delegate for Escape, Return and typing. */
@interface AscoltoLiveSearchField : NSTextField
@end
@implementation AscoltoLiveSearchField
@end

/* Wrapping turn text. NSTextField keeps the wrap width it had when the string
 * was set; keep its preferred width on the width the layout gives it. */
@interface AscoltoLiveTextLabel : NSTextField
@end
@implementation AscoltoLiveTextLabel
- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (newSize.width > 0 && fabs(self.preferredMaxLayoutWidth - newSize.width) > 0.5) {
        self.preferredMaxLayoutWidth = newSize.width;
        [self invalidateIntrinsicContentSize];
    }
}
@end

static NSTextField* live_wrapping_label(NSString* text, NSFont* font, NSColor* color) {
    AscoltoLiveTextLabel* label = [[AscoltoLiveTextLabel alloc] initWithFrame:NSMakeRect(0, 0, 380, 20)];
    label.stringValue = text ?: @"";
    label.font = font;
    label.textColor = color;
    label.bezeled = NO;
    label.editable = NO;
    label.selectable = NO;
    label.drawsBackground = NO;
    label.cell.wraps = YES;
    label.cell.usesSingleLineMode = NO;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.preferredMaxLayoutWidth = 380;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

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
            turn.unavailable = parts.count > 2 && [live_trimmed(parts[2]) isEqual:@"unavailable"];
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

/* A turn shows the translation it actually has. One missing pack must not hide
 * translations that succeeded earlier in the same call, so the current badge
 * state is never applied to a finished turn. */
static BOOL live_turn_translated(AscoltoLiveTurn* turn) {
    return turn.translation.length > 0 && !turn.unavailable;
}

static NSArray<AscoltoLiveSearchMatch*>* ascolto_live_search_matches(
    NSArray<AscoltoLiveTurn*>* turns, NSString* query) {
    if (!query.length) return @[];
    NSMutableArray<AscoltoLiveSearchMatch*>* matches = [NSMutableArray array];
    NSStringCompareOptions options = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    for (NSUInteger turnIndex = 0; turnIndex < turns.count; turnIndex++) {
        AscoltoLiveTurn* turn = turns[turnIndex];
        NSArray<NSString*>* fields = live_turn_translated(turn)
            ? @[@"translation", @"original"] : @[@"original"];
        for (NSString* field in fields) {
            NSString* text = [field isEqualToString:@"translation"] ? turn.translation : turn.original;
            NSRange remaining = NSMakeRange(0, text.length);
            while (remaining.length) {
                NSRange found = [text rangeOfString:query options:options range:remaining];
                if (found.location == NSNotFound) break;
                AscoltoLiveSearchMatch* match = [AscoltoLiveSearchMatch new];
                match.turnIndex = turnIndex;
                match.field = field;
                match.range = found;
                [matches addObject:match];
                remaining.location = NSMaxRange(found);
                remaining.length = text.length - remaining.location;
            }
        }
    }
    return matches;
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
/* Search highlights: the current occurrence is the strong amber from the
 * board, the others keep the quiet optional tone. */
static NSColor* live_search_current(void) { return live_color(0xF6C65B, 0x7A5A12); }
/* Active magnifier: filled ink in light, inverted in the dark panel. */
static NSColor* live_search_active_fill(void) { return live_color(0x1C3029, 0xF4F6EF); }
static NSColor* live_search_active_ink(void) { return live_color(0xFFFFFF, 0x1C3029); }
static NSColor* live_search_other(void) { return [AscoltoTheme toneFill:AscoltoToneOptional]; }

static NSAttributedString* live_search_attributed(NSString* text, NSFont* font, NSColor* color,
                                                  NSArray<NSValue*>* ranges, NSIndexSet* current) {
    NSMutableAttributedString* result =
        [[NSMutableAttributedString alloc] initWithString:text ?: @"" attributes:@{
            NSFontAttributeName: font, NSForegroundColorAttributeName: color}];
    for (NSUInteger index = 0; index < ranges.count; index++) {
        NSRange range = ranges[index].rangeValue;
        if (NSMaxRange(range) > result.length) continue;
        [result addAttributes:@{
            NSBackgroundColorAttributeName: [current containsIndex:index]
                ? live_search_current() : live_search_other(),
            NSForegroundColorAttributeName: AscoltoTheme.ink,
        } range:range];
    }
    return result;
}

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

/* The panel's own responder handles Escape when the search field is not the
 * first responder, e.g. after clicking a turn or an arrow. */
@interface AscoltoLivePanelWindow : NSPanel
@property (nonatomic, copy) void (^cancelHandler)(void);
@end
@implementation AscoltoLivePanelWindow
- (void)cancelOperation:(id)sender {
    if (self.cancelHandler) self.cancelHandler();
    else [super cancelOperation:sender];
}
@end

/* Borderless button that can carry a quiet fill and a round outline. */
@interface AscoltoPanelButton : NSButton
@property (nonatomic, strong) NSColor* fillColor;
@property (nonatomic, strong) NSColor* strokeColor;
@property (nonatomic, assign) CGFloat strokeWidth;
@property (nonatomic, assign) CGFloat cornerRadius;
@end
@implementation AscoltoPanelButton
/* NSButton reserves bezel margins around its alignment rect; these buttons draw
 * their own shape, so the constrained size must be the drawn size. */
- (NSEdgeInsets)alignmentRectInsets { return NSEdgeInsetsZero; }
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

@interface AscoltoLivePanel () <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, assign) ascolto_live_app_t* app;
@property (nonatomic, strong) NSView* header;
@property (nonatomic, strong) NSView* footer;
@property (nonatomic, strong) NSView* searchBar;
@property (nonatomic, strong) NSScrollView* scroll;
@property (nonatomic, strong) NSStackView* turns;
@property (nonatomic, strong) NSView* emptyState;
@property (nonatomic, strong) NSTextField* stateLabel;
@property (nonatomic, strong) NSTextField* directionLabel;
@property (nonatomic, strong) AscoltoFillView* statusDot;
@property (nonatomic, strong) AscoltoPanelButton* languageButton;
@property (nonatomic, strong) AscoltoPanelButton* searchButton;
@property (nonatomic, strong) AscoltoPanelButton* sizeButton;
@property (nonatomic, strong) AscoltoPanelButton* closeButton;
@property (nonatomic, strong) AscoltoPanelButton* pauseButton;
@property (nonatomic, strong) AscoltoPanelButton* stopButton;
@property (nonatomic, strong) AscoltoPanelButton* searchPrev;
@property (nonatomic, strong) AscoltoPanelButton* searchNext;
@property (nonatomic, strong) AscoltoPanelButton* searchClose;
@property (nonatomic, strong) AscoltoLiveSearchField* searchField;
@property (nonatomic, strong) NSTextField* searchCount;
@property (nonatomic, strong) NSLayoutConstraint* searchHeight;
@property (nonatomic, strong) NSLayoutConstraint* stopWidth;
@property (nonatomic, strong) NSTextField* footerStatus;
@property (nonatomic, strong) AscoltoPanelButton* backToLive;
@property (nonatomic, strong) NSRunningApplication* previousApplication;
@property (nonatomic, copy) NSString* searchQuery;
@property (nonatomic, strong) NSArray<AscoltoLiveSearchMatch*>* searchMatches;
@property (nonatomic, strong) NSArray<NSView*>* turnViews;
@property (nonatomic, assign) NSInteger renderedTurns;
@property (nonatomic, assign) NSInteger searchIndex;
@property (nonatomic, assign) NSInteger renderedSearchIndex;
@property (nonatomic, assign) NSInteger renderedSearchMatches;
@property (nonatomic, copy) NSString* renderedSearchQuery;
@property (nonatomic, assign) BOOL renderedLanguageMissing;
@property (nonatomic, assign) BOOL renderedSearchActive;
@property (nonatomic, assign) BOOL languageMissing;
@property (nonatomic, strong) NSOperationQueue* archiveQueue;
@property (nonatomic, strong) NSBlockOperation* archiveRead;
@property (nonatomic, copy) NSArray<NSString*>* archiveKey;
@property (nonatomic) int64_t archivePosition;
@property (nonatomic) double archiveTimeOffset;
@property (nonatomic, strong) NSMutableArray<AscoltoLiveTurn*>* archiveTurns;
@property (nonatomic, strong) NSMutableArray<AscoltoLiveSearchMatch*>* archiveMatches;
@property (nonatomic) BOOL showingArchiveSearch;
@property (nonatomic) BOOL captionWriteFailed;
@property (nonatomic, copy) NSString* lastPanelText;
@property (nonatomic, assign) BOOL searchActive;
@property (nonatomic, assign) BOOL following;
@property (nonatomic, assign) BOOL followingBeforeSearch;
@property (nonatomic, assign) BOOL stopConfirming;
@property (nonatomic, assign) BOOL wasRecording;
@property (nonatomic, assign) BOOL adjustingScroll;
@property (nonatomic, assign) BOOL positioned;
@property (nonatomic, assign) CGFloat textSize;
- (void)resetSearch;
- (void)endSearch;
- (void)beginSearch;
- (void)resignSearchFocus;
- (void)releaseSearchFocus;
- (void)updateSearchControls;
- (void)scrollToCurrentMatch;
- (void)toggleSearch:(id)sender;
- (void)closeSearch:(id)sender;
- (void)previousMatch:(id)sender;
- (void)nextMatch:(id)sender;
@end

@implementation AscoltoLivePanel

- (CGFloat)textSizeForIndex:(NSInteger)index {
    return index == 0 ? 14 : index == 2 ? 18 : 16;
}

- (NSInteger)storedTextSizeIndex {
    return AscoltoLivePanelTextSizeIndex();
}

- (instancetype)initWithApp:(ascolto_live_app_t*)app {
    self = [super init];
    if (!self) return nil;
    _app = app;
    _archiveQueue = [NSOperationQueue new];
    _archiveQueue.maxConcurrentOperationCount = 1;
    _archiveQueue.qualityOfService = NSQualityOfServiceUtility;
    _textSize = [self textSizeForIndex:[self storedTextSizeIndex]];
    _renderedTurns = -1;
    _following = YES;
    _wasRecording = NO;

    _panel = [[AscoltoLivePanelWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 560)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                  NSWindowStyleMaskResizable | NSWindowStyleMaskNonactivatingPanel |
                                                  NSWindowStyleMaskFullSizeContentView
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.title = ASTR(@"Live transcript");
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
    _panel.sharingType = AscoltoLivePanelHideOnShare()
        ? NSWindowSharingNone : NSWindowSharingReadOnly;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(livePanelSettingsDidChange:)
                                                 name:AscoltoLivePanelSettingsDidChangeNotification
                                               object:nil];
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

    _searchButton = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_searchButton, @"magnifyingglass", nil, self, @selector(toggleSearch:),
                         ASTR(@"Search"));
    _searchButton.image = [AscoltoTheme symbolNamed:@"magnifyingglass" pointSize:15
                                              weight:NSFontWeightSemibold];
    _searchButton.fillColor = live_control();
    _searchButton.cornerRadius = 9;
    _searchButton.identifier = @"liveSearch";
    [header addSubview:_searchButton];

    AscoltoMissingLanguageSlash* slash = [[AscoltoMissingLanguageSlash alloc] initWithFrame:NSZeroRect];
    slash.translatesAutoresizingMaskIntoConstraints = NO;
    [language addSubview:slash];
    [header addSubview:language];

    NSView* headerRule = [[AscoltoLiveRule alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    headerRule.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:headerRule];

    /* Search row under the header: magnifier, query, count, arrows and close. */
    NSView* searchBar = [[NSView alloc] initWithFrame:NSZeroRect];
    searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    searchBar.hidden = YES;
    _searchBar = searchBar;
    [content addSubview:searchBar];

    AscoltoFillView* searchPill = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    searchPill.fillColor = live_control();
    searchPill.cornerRadius = 19;
    searchPill.translatesAutoresizingMaskIntoConstraints = NO;
    searchPill.identifier = @"liveSearchBar";
    [searchBar addSubview:searchPill];

    NSImageView* searchIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    searchIcon.image = [AscoltoTheme symbolNamed:@"magnifyingglass" pointSize:14
                                            weight:NSFontWeightRegular];
    searchIcon.contentTintColor = AscoltoTheme.muted;
    searchIcon.imageScaling = NSImageScaleProportionallyDown;
    searchIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [searchPill addSubview:searchIcon];

    AscoltoLiveSearchField* field = [[AscoltoLiveSearchField alloc] initWithFrame:NSZeroRect];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    field.bordered = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.font = [NSFont systemFontOfSize:15];
    field.textColor = AscoltoTheme.ink;
    field.placeholderString = ASTR(@"Search");
    field.identifier = @"liveSearchField";
    field.cell.usesSingleLineMode = YES;
    field.maximumNumberOfLines = 1;
    [field setAccessibilityLabel:ASTR(@"Search")];
    field.delegate = self;
    _searchField = field;
    [searchPill addSubview:field];
    __weak AscoltoLivePanel* weakSelf = self;
    ((AscoltoLivePanelWindow*)_panel).cancelHandler = ^{ [weakSelf endSearch]; };

    _searchCount = [AscoltoTheme label:@"" font:[NSFont systemFontOfSize:11] color:AscoltoTheme.muted];
    _searchCount.alignment = NSTextAlignmentRight;
    _searchCount.maximumNumberOfLines = 1;
    _searchCount.translatesAutoresizingMaskIntoConstraints = NO;
    _searchCount.identifier = @"liveSearchCount";
    [_searchCount setContentHuggingPriority:NSLayoutPriorityRequired
                              forOrientation:NSLayoutConstraintOrientationHorizontal];
    [searchPill addSubview:_searchCount];

    _searchPrev = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_searchPrev, @"chevron.up", nil, self, @selector(previousMatch:),
                         ASTR(@"Previous result"));
    _searchPrev.image = [AscoltoTheme symbolNamed:@"chevron.up" pointSize:11 weight:NSFontWeightSemibold];
    _searchPrev.contentTintColor = AscoltoTheme.ink;
    _searchPrev.identifier = @"liveSearchPrev";
    [searchPill addSubview:_searchPrev];

    _searchNext = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_searchNext, @"chevron.down", nil, self, @selector(nextMatch:),
                         ASTR(@"Next result"));
    _searchNext.image = [AscoltoTheme symbolNamed:@"chevron.down" pointSize:11 weight:NSFontWeightSemibold];
    _searchNext.contentTintColor = AscoltoTheme.ink;
    _searchNext.identifier = @"liveSearchNext";
    [searchPill addSubview:_searchNext];

    _searchClose = [[AscoltoPanelButton alloc] initWithFrame:NSZeroRect];
    live_panel_configure(_searchClose, @"xmark", nil, self, @selector(closeSearch:),
                         ASTR(@"Close search"));
    _searchClose.image = [AscoltoTheme symbolNamed:@"xmark" pointSize:12 weight:NSFontWeightSemibold];
    _searchClose.contentTintColor = AscoltoTheme.ink;
    _searchClose.identifier = @"liveSearchClose";
    [searchPill addSubview:_searchClose];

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

    _footerStatus = [AscoltoTheme label:@""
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
        [_stateLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_searchButton.leadingAnchor constant:-8],
        [_directionLabel.leadingAnchor constraintEqualToAnchor:_stateLabel.leadingAnchor],
        [_directionLabel.topAnchor constraintEqualToAnchor:_stateLabel.bottomAnchor constant:3],
        [_directionLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_searchButton.leadingAnchor constant:-8],
        [_closeButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-14],
        [_closeButton.centerYAnchor constraintEqualToAnchor:_stateLabel.centerYAnchor constant:2],
        [_closeButton.widthAnchor constraintEqualToConstant:26],
        [_closeButton.heightAnchor constraintEqualToConstant:26],
        [_sizeButton.trailingAnchor constraintEqualToAnchor:_closeButton.leadingAnchor constant:-8],
        [_sizeButton.centerYAnchor constraintEqualToAnchor:_closeButton.centerYAnchor],
        [_sizeButton.widthAnchor constraintEqualToConstant:34],
        [_sizeButton.heightAnchor constraintEqualToConstant:28],
        [_searchButton.trailingAnchor constraintEqualToAnchor:_sizeButton.leadingAnchor constant:-6],
        [_searchButton.centerYAnchor constraintEqualToAnchor:_sizeButton.centerYAnchor],
        [_searchButton.widthAnchor constraintEqualToConstant:32],
        [_searchButton.heightAnchor constraintEqualToConstant:30],
        [_languageButton.trailingAnchor constraintEqualToAnchor:_searchButton.leadingAnchor constant:-6],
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
        [_scroll.topAnchor constraintEqualToAnchor:searchBar.bottomAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:footer.topAnchor],
        [searchBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [searchBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [searchBar.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [searchPill.leadingAnchor constraintEqualToAnchor:searchBar.leadingAnchor constant:17],
        [searchPill.trailingAnchor constraintEqualToAnchor:searchBar.trailingAnchor constant:-17],
        [searchPill.topAnchor constraintEqualToAnchor:searchBar.topAnchor constant:9],
        [searchPill.heightAnchor constraintEqualToConstant:38],
        [searchIcon.leadingAnchor constraintEqualToAnchor:searchPill.leadingAnchor constant:8],
        [searchIcon.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [searchIcon.widthAnchor constraintEqualToConstant:16],
        [searchIcon.heightAnchor constraintEqualToConstant:16],
        [field.leadingAnchor constraintEqualToAnchor:searchIcon.trailingAnchor constant:10],
        [field.trailingAnchor constraintEqualToAnchor:_searchCount.leadingAnchor constant:-10],
        [field.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [_searchCount.trailingAnchor constraintEqualToAnchor:_searchPrev.leadingAnchor constant:-9],
        [_searchCount.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [_searchPrev.trailingAnchor constraintEqualToAnchor:_searchNext.leadingAnchor],
        [_searchPrev.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [_searchPrev.widthAnchor constraintEqualToConstant:24],
        [_searchPrev.heightAnchor constraintEqualToConstant:24],
        [_searchNext.trailingAnchor constraintEqualToAnchor:_searchClose.leadingAnchor constant:-10],
        [_searchNext.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [_searchNext.widthAnchor constraintEqualToConstant:24],
        [_searchNext.heightAnchor constraintEqualToConstant:24],
        [_searchClose.trailingAnchor constraintEqualToAnchor:searchPill.trailingAnchor constant:-13],
        [_searchClose.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [_searchClose.widthAnchor constraintEqualToConstant:24],
        [_searchClose.heightAnchor constraintEqualToConstant:24],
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
    _searchHeight = [searchBar.heightAnchor constraintEqualToConstant:0];
    _searchHeight.active = YES;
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
    if (_app) {
        ascolto_live_snapshot_t snapshot;
        ascolto_live_app_read_snapshot(_app, &snapshot);
        _wasRecording = (snapshot.state == ASCOLTO_STATE_RECORDING ||
                         snapshot.state == ASCOLTO_STATE_STOPPING ||
                         snapshot.state == ASCOLTO_STATE_PAUSED);
    }
    [self resetSearch];
    /* orderFrontRegardless never makes the panel key: the call app keeps focus. */
    [_panel orderFrontRegardless];
    [self refresh];
    [self scrollToBottom];
}

- (void)hide {
    _wasRecording = NO;
    _stopConfirming = NO;
    [self resetSearch];
    [self resignSearchFocus];
    [self updateFooter];
    [_panel orderOut:nil];
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    _stopConfirming = NO;
    [self resetSearch];
    [self resignSearchFocus];
    [self updateFooter];
}

- (void)closePanel:(id)sender {
    (void)sender;
    [self hide];
}

- (void)resetSearch {
    _searchActive = NO;
    _searchQuery = @"";
    _searchMatches = @[];
    _searchIndex = 0;
    _searchCount.stringValue = @"";
    [_searchField setStringValue:@""];
    _searchBar.hidden = YES;
    _searchHeight.constant = 0;
    /* The header control stops reading as active. */
    _searchButton.fillColor = live_control();
    _searchButton.contentTintColor = AscoltoTheme.muted;
    _renderedTurns = -1;
    _renderedSearchActive = NO;
    _renderedSearchIndex = -1;
    _renderedSearchMatches = 0;
}

- (void)releaseSearchFocus {
    [_panel makeFirstResponder:nil];
    if (!_panel.isKeyWindow) return;
    /* A nonactivating panel keeps keyboard focus until it leaves the screen;
     * ordering it back in returns focus to the call app without activating
     * Ascolto. */
    [_panel orderOut:nil];
    [_panel orderFrontRegardless];
}

- (void)endSearch {
    if (!_searchActive) return;
    [self resetSearch];
    _following = _followingBeforeSearch;
    [self resignSearchFocus];
    [self releaseSearchFocus];
    [self refresh];
    if (_following) [self scrollToBottom];
    _backToLive.hidden = _following || [self isAtBottom];
}

- (void)beginSearch {
    if (_searchActive) return;
    _searchActive = YES;
    _followingBeforeSearch = _following;
    _searchQuery = @"";
    _searchIndex = 0;
    [_searchField setStringValue:@""];
    _searchBar.hidden = NO;
    _searchHeight.constant = 47;
    _searchButton.fillColor = live_search_active_fill();
    _searchButton.contentTintColor = live_search_active_ink();
    _renderedTurns = -1;
    [self refresh];
    /* Search is the one deliberate focus hand-off: activate so the field can
     * take the keyboard, then give it back on Escape or close. */
    if (!_previousApplication)
        _previousApplication = NSWorkspace.sharedWorkspace.frontmostApplication;
    [NSApp activateIgnoringOtherApps:YES];
    [_panel makeKeyWindow];
    [_panel makeFirstResponder:_searchField];
}

- (void)resignSearchFocus {
    [_panel makeFirstResponder:nil];
    NSRunningApplication* previous = _previousApplication;
    _previousApplication = nil;
    /* Give focus back only while search still holds it; if the user moved to
     * another app meanwhile, leave that app alone. */
    if (!NSApp.isActive || !previous) return;
    if (previous.processIdentifier != NSProcessInfo.processInfo.processIdentifier)
        [previous activateWithOptions:0];
}

- (void)toggleSearch:(id)sender {
    (void)sender;
    if (_searchActive) [self endSearch];
    else [self beginSearch];
}

- (void)closeSearch:(id)sender {
    (void)sender;
    [self endSearch];
}

- (void)previousMatch:(id)sender {
    (void)sender;
    if (!_searchMatches.count) return;
    _searchIndex = (_searchIndex + (NSInteger)_searchMatches.count - 1) %
                   (NSInteger)_searchMatches.count;
    [self refresh];
}

- (void)nextMatch:(id)sender {
    (void)sender;
    if (!_searchMatches.count) return;
    _searchIndex = (_searchIndex + 1) % (NSInteger)_searchMatches.count;
    [self refresh];
}

- (void)updateSearchControls {
    NSUInteger total = _searchMatches.count;
    if (!_searchActive || !_searchQuery.length) _searchCount.stringValue = @"";
    else if (!total) _searchCount.stringValue = ASTR(@"No results");
    else _searchCount.stringValue = [NSString stringWithFormat:ASTR(@"%lu of %lu"),
                                     (unsigned long)(_searchIndex + 1), (unsigned long)total];
    _searchPrev.enabled = total > 0;
    _searchNext.enabled = total > 0;
}

- (void)scrollToCurrentMatch {
    if (!_searchActive || !_searchMatches.count) return;
    AscoltoLiveSearchMatch* match = _searchMatches[_searchIndex];
    NSUInteger index = _showingArchiveSearch ? 0 : match.turnIndex;
    if (index >= _turnViews.count) return;
    NSView* view = _turnViews[index];
    [view scrollRectToVisible:NSInsetRect(view.bounds, 0, -8)];
}

- (void)controlTextDidChange:(NSNotification*)notification {
    if (notification.object != _searchField) return;
    _searchQuery = [_searchField.stringValue copy];
    _searchIndex = 0;
    [self refresh];
}

- (BOOL)control:(NSControl*)control textView:(NSTextView*)textView
    doCommandBySelector:(SEL)command {
    (void)textView;
    if (control != _searchField) return NO;
    if (command == @selector(cancelOperation:)) {
        [self endSearch];
        return YES;
    }
    if (command == @selector(insertNewline:)) {
        [self nextMatch:nil];
        return YES;
    }
    return NO;
}

- (void)livePanelSettingsDidChange:(NSNotification*)notification {
    (void)notification;
    [self applySettings];
}

- (void)applySettings {
    _panel.sharingType = AscoltoLivePanelHideOnShare()
        ? NSWindowSharingNone : NSWindowSharingReadOnly;
    CGFloat newSize = [self textSizeForIndex:AscoltoLivePanelTextSizeIndex()];
    if (fabs(_textSize - newSize) > 0.01) {
        _textSize = newSize;
        _renderedTurns = -1;
    }
    [self updateFooter];
    [self refresh];
}

- (void)cycleTextSize:(id)sender {
    (void)sender;
    NSInteger index = ([self storedTextSizeIndex] + 1) % 3;
    [NSUserDefaults.standardUserDefaults setInteger:index forKey:@"livePanelTextSize"];
    [[NSNotificationCenter defaultCenter] postNotificationName:AscoltoLivePanelSettingsDidChangeNotification object:nil];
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
    if (_stopConfirming) {
        _footerStatus.stringValue = ASTR(@"Click to confirm");
    } else if (_captionWriteFailed) {
        _footerStatus.stringValue = ASTR(@"Live captions could not be saved.");
    } else if (AscoltoLivePanelHideOnShare()) {
        _footerStatus.stringValue = ASTR(@"Excluded from screen sharing when possible");
    } else {
        _footerStatus.stringValue = @"";
    }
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
    BOOL paused = snapshot->session_paused && snapshot->state == ASCOLTO_STATE_RECORDING;
    _pauseButton.image = [AscoltoTheme symbolNamed:(paused ? @"play.fill" : @"pause.fill")
                                           pointSize:17 weight:NSFontWeightRegular];
    NSString* label = paused ? ASTR(@"Continue") : ASTR(@"Pause");
    _pauseButton.toolTip = label;
    [_pauseButton setAccessibilityLabel:label];
    /* Pause and Stop act on an open call; with none they are removed from use
       instead of pressing into a no-op. */
    BOOL live = snapshot->state == ASCOLTO_STATE_RECORDING;
    _pauseButton.enabled = live;
    _stopButton.enabled = live;
}

- (NSString*)stateTextForSnapshot:(const ascolto_live_snapshot_t*)snapshot {
    if (snapshot->state == ASCOLTO_STATE_RECORDING) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double elapsed = snapshot->session_start_s > 0
            ? (double)now.tv_sec + (double)now.tv_nsec / 1e9 - snapshot->session_start_s : 0;
        unsigned long seconds = (unsigned long)MAX(0.0, elapsed);
        NSString* time = [NSString stringWithFormat:@"%02lu:%02lu", seconds / 60, seconds % 60];
        if (snapshot->session_paused)
            return [NSString stringWithFormat:@"%@ · %@", ASTR(@"Paused"), time];
        /* The live transcript reads the others' channel, so a call with no
           system audio has nothing to show; saying it beats an empty panel. */
        if (snapshot->mic_samples > 0 && snapshot->sys_samples > 0 &&
            snapshot->sys_padding >= snapshot->sys_samples)
            return [NSString stringWithFormat:@"%@ · %@", ASTR(@"No system audio · your voice only"), time];
        return [NSString stringWithFormat:ASTR(@"Listening · %@"), time];
    }
    if (snapshot->state == ASCOLTO_STATE_PAUSED) return ASTR(@"Paused");
    if (snapshot->state == ASCOLTO_STATE_STOPPING) return ASTR(@"Saving…");
    return ASTR(@"Waiting");
}

- (AscoltoLiveTurnView*)turnView:(AscoltoLiveTurn*)turn index:(NSUInteger)index
                       highlighted:(BOOL)highlighted {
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
    BOOL translated = live_turn_translated(turn);
    NSString* primary = translated ? turn.translation : turn.original;
    /* Original only is quieter than a translation, as in the design. */
    /* The type follows the turn, not the current pack: a translated turn keeps
       its translation in the reading size even while a later pack is missing. */
    NSFont* mainFont = translated
        ? [NSFont systemFontOfSize:_textSize weight:NSFontWeightSemibold]
        : [NSFont systemFontOfSize:MAX(11, _textSize - 2) weight:NSFontWeightRegular];
    NSFont* secondaryFont = [AscoltoTheme captionFont];

    NSMutableArray<NSValue*>* primaryRanges = [NSMutableArray array];
    NSMutableArray<NSValue*>* secondaryRanges = [NSMutableArray array];
    NSMutableIndexSet* primaryCurrent = [NSMutableIndexSet indexSet];
    NSMutableIndexSet* secondaryCurrent = [NSMutableIndexSet indexSet];
    if (_searchActive) {
        for (NSUInteger matchIndex = 0; matchIndex < _searchMatches.count; matchIndex++) {
            AscoltoLiveSearchMatch* match = _searchMatches[matchIndex];
            if (match.turnIndex != index) continue;
            BOOL current = (NSInteger)matchIndex == _searchIndex;
            BOOL isPrimary = [match.field isEqualToString:@"translation"]
                ? translated : !translated;
            if (isPrimary) {
                if (current) [primaryCurrent addIndex:primaryRanges.count];
                [primaryRanges addObject:[NSValue valueWithRange:match.range]];
            } else {
                if (current) [secondaryCurrent addIndex:secondaryRanges.count];
                [secondaryRanges addObject:[NSValue valueWithRange:match.range]];
            }
        }
    }

    NSTextField* main = live_wrapping_label(primary, mainFont, AscoltoTheme.ink);
    main.identifier = @"livePrimary";
    if (primaryRanges.count)
        main.attributedStringValue = live_search_attributed(primary, mainFont, AscoltoTheme.ink,
                                                            primaryRanges, primaryCurrent);

    NSMutableArray<NSView*>* lines = [NSMutableArray arrayWithObjects:head, main, nil];
    if (translated && turn.original.length) {
        NSTextField* original = live_wrapping_label(turn.original, secondaryFont, AscoltoTheme.muted);
        original.identifier = @"liveSecondary";
        if (secondaryRanges.count)
            original.attributedStringValue = live_search_attributed(turn.original, secondaryFont,
                                                                   AscoltoTheme.muted, secondaryRanges,
                                                                   secondaryCurrent);
        [lines addObject:original];
    } else if (turn.unavailable && !_languageMissing) {
        /* Only the turn that requested a translation can report a failed one. */
        NSTextField* note = live_wrapping_label(unavailable, [AscoltoTheme captionFont], AscoltoTheme.muted);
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
    NSMutableArray<NSView*>* views = [NSMutableArray array];
    NSRange visible = NSMakeRange(0, turns.count);
    if (_showingArchiveSearch && _searchMatches.count)
        visible = NSMakeRange(_searchMatches[_searchIndex].turnIndex, 1);
    for (NSUInteger index = visible.location; index < NSMaxRange(visible); index++) {
        /* The missing-language view reads original only, without the latest
         * box; search keeps the amber highlights on their own. */
        BOOL highlighted = !_languageMissing && !_searchActive && index + 1 == turns.count;
        AscoltoLiveTurnView* view = [self turnView:turns[index] index:index highlighted:highlighted];
        [_turns addArrangedSubview:view];
        [view.widthAnchor constraintEqualToAnchor:_turns.widthAnchor].active = YES;
        [views addObject:view];
    }
    _turnViews = views;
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
    if (_adjustingScroll || _searchActive) return;
    BOOL atBottom = [self isAtBottom];
    _following = atBottom;
    _backToLive.hidden = atBottom;
}

/* Once the panel has evicted a turn, search the committed JSONL off-main. A
 * query keeps only matching turns and resumes at its last complete record when
 * new captions arrive. Navigating a match creates views only for that turn. */
- (void)searchArchive:(NSString*)path through:(int64_t)end {
    NSArray* key = end > 0 && _searchActive && _searchQuery.length && path.length
        ? @[path, _searchQuery] : nil;
    if (![key isEqual:_archiveKey] && (key || _archiveKey)) {
        [_archiveRead cancel];
        _archiveRead = nil;
        _archiveKey = key;
        _archivePosition = 0;
        _archiveTimeOffset = 0;
        _archiveTurns = key ? [NSMutableArray array] : nil;
        _archiveMatches = key ? [NSMutableArray array] : nil;
        _renderedTurns = -1;
    }
    if (!key || _archiveRead || end <= _archivePosition) return;

    NSString* query = _searchQuery;
    int64_t begin = _archivePosition;
    double initialOffset = _archiveTimeOffset;
    NSUInteger firstTurn = _archiveTurns.count;
    NSBlockOperation* read = [NSBlockOperation new];
    __weak NSBlockOperation* weakRead = read;
    __weak AscoltoLivePanel* weakSelf = self;
    [read addExecutionBlock:^{
        NSBlockOperation* operation = weakRead;
        NSMutableArray* turns = [NSMutableArray array];
        NSMutableArray* matches = [NSMutableArray array];
        double offset = initialOffset;
        int64_t position = begin;
        FILE* file = fopen(path.fileSystemRepresentation, "rb");
        if (file && !fseeko(file, begin, SEEK_SET)) {
            char* bytes = NULL;
            size_t capacity = 0;
            while (position < end && !operation.cancelled) {
                ssize_t length = getline(&bytes, &capacity, file);
                if (length <= 0 || bytes[length - 1] != '\n' || length > end - position) break;
                position += length;
                @autoreleasepool {
                    NSData* line = [NSData dataWithBytesNoCopy:bytes length:(NSUInteger)length freeWhenDone:NO];
                    id entry = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
                    if (![entry isKindOfClass:NSDictionary.class]) continue;
                    if ([entry[@"event"] isEqual:@"live_translation_start"]) {
                        id start = entry[@"start_offset_s"];
                        offset = [start isKindOfClass:NSNumber.class] ? [start doubleValue] : 0;
                        continue;
                    }
                    if (![entry[@"event"] isEqual:@"live_translation"] ||
                        ![entry[@"text"] isKindOfClass:NSString.class] ||
                        ![entry[@"start_s"] isKindOfClass:NSNumber.class]) continue;
                    AscoltoLiveTurn* turn = [AscoltoLiveTurn new];
                    turn.original = entry[@"text"];
                    turn.speaker = [entry[@"channel"] isEqual:@"MIC"] ? @"Io" : @"Altri";
                    if ([entry[@"language"] isKindOfClass:NSString.class]) turn.language = entry[@"language"];
                    NSUInteger seconds = (NSUInteger)MAX(0, llround([entry[@"start_s"] doubleValue] + offset));
                    turn.time = [NSString stringWithFormat:@"%02lu:%02lu", (unsigned long)(seconds/60), (unsigned long)(seconds%60)];
                    NSDictionary* translation = entry[@"translation"];
                    if ([translation isKindOfClass:NSDictionary.class]) {
                        if ([translation[@"text"] isKindOfClass:NSString.class]) turn.translation = translation[@"text"];
                        turn.unavailable = [translation[@"status"] isEqual:@"unavailable"];
                    }
                    NSArray* found = ascolto_live_search_matches(@[turn], query);
                    if (!found.count) continue;
                    for (AscoltoLiveSearchMatch* match in found) match.turnIndex = firstTurn + turns.count;
                    [turns addObject:turn];
                    [matches addObjectsFromArray:found];
                }
            }
            free(bytes);
        }
        if (file) fclose(file);
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoLivePanel* panel = weakSelf;
            if (!panel || operation.cancelled || panel.archiveRead != operation) return;
            panel.archiveRead = nil;
            if (position == begin) return;
            [panel.archiveTurns addObjectsFromArray:turns];
            [panel.archiveMatches addObjectsFromArray:matches];
            panel.archivePosition = position;
            panel.archiveTimeOffset = offset;
            panel.renderedTurns = -1;
            [panel refresh];
        });
    }];
    _archiveRead = read;
    [_archiveQueue addOperation:read];
}

- (void)refresh {
    if (!_app) return;
    char text[16384] = {0};
    bool languageMissing = false;
    ascolto_live_archive_snapshot_t archive = {0};
    ascolto_live_app_copy_panel_state(_app, text, sizeof(text), NULL, 0, NULL, &languageMissing, &archive);
    ascolto_live_snapshot_t snapshot;
    ascolto_live_app_read_snapshot(_app, &snapshot);

    BOOL isRecordingState = (snapshot.state == ASCOLTO_STATE_RECORDING ||
                             snapshot.state == ASCOLTO_STATE_STOPPING ||
                             snapshot.state == ASCOLTO_STATE_PAUSED);
    BOOL stopped = _wasRecording && (snapshot.state == ASCOLTO_STATE_IDLE);
    if (isRecordingState) {
        _wasRecording = YES;
    } else if (snapshot.state == ASCOLTO_STATE_IDLE) {
        _wasRecording = NO;
    }

    if (stopped && !AscoltoLivePanelStayOpen() && _panel.isVisible) {
        [self hide];
        return;
    }

    _languageMissing = languageMissing;
    _captionWriteFailed = archive.write_failed;
    NSString* panelText = [NSString stringWithUTF8String:text] ?: @"";
    NSArray<AscoltoLiveTurn*>* turns = ascolto_parse_live_turns(panelText);

    _stateLabel.stringValue = [self stateTextForSnapshot:&snapshot];
    _statusDot.fillColor = snapshot.session_paused
        ? [AscoltoTheme toneInk:AscoltoToneOptional]
        : snapshot.state == ASCOLTO_STATE_RECORDING ? [AscoltoTheme toneInk:AscoltoToneRequired] : AscoltoTheme.muted;
    NSString* code = turns.lastObject.language.length ? turns.lastObject.language
        : [NSString stringWithUTF8String:snapshot.config.language];
    /* The direction only means something once translation is on; until then the
       panel is a plain transcript and must not claim a target language. */
    NSString* direction = !snapshot.config.live_translation ? @""
        : languageMissing ? ASTR(@"Original only")
        : [NSString stringWithFormat:@"%@ → %@", ascolto_language_name(code), ASTR(@"Italian")];
    _directionLabel.stringValue = direction.length
        ? [direction stringByAppendingString:@" · ⌥⌘L"] : @"· ⌥⌘L";
    _languageButton.hidden = !languageMissing;

    if (snapshot.state != ASCOLTO_STATE_RECORDING && _stopConfirming) _stopConfirming = NO;
    [self refreshPauseButton:&snapshot];
    [self updateFooter];

    [self searchArchive:[NSString stringWithUTF8String:archive.path] through:archive.end];
    _showingArchiveSearch = _archivePosition > 0;
    if (_showingArchiveSearch) {
        turns = _archiveTurns;
        _searchMatches = _archiveMatches;
    } else {
        _searchMatches = ascolto_live_search_matches(turns, _searchQuery);
    }
    if ((NSInteger)_searchMatches.count <= _searchIndex)
        _searchIndex = MAX(0, (NSInteger)_searchMatches.count - 1);
    [self updateSearchControls];

    BOOL searchChanged = _searchActive != _renderedSearchActive ||
        (_searchActive && (![(_searchQuery ?: @"") isEqualToString:(_renderedSearchQuery ?: @"")] ||
                           _searchIndex != _renderedSearchIndex ||
                           (NSInteger)_searchMatches.count != _renderedSearchMatches));
    BOOL textChanged = ![panelText isEqualToString:_lastPanelText];
    _lastPanelText = panelText;
    BOOL rerender = (textChanged && !_showingArchiveSearch) || (NSInteger)turns.count != _renderedTurns ||
                    languageMissing != _renderedLanguageMissing || searchChanged;
    if (rerender) {
        _renderedTurns = (NSInteger)turns.count;
        _renderedLanguageMissing = languageMissing;
        _renderedSearchActive = _searchActive;
        _renderedSearchQuery = [_searchQuery copy];
        _renderedSearchIndex = _searchIndex;
        _renderedSearchMatches = (NSInteger)_searchMatches.count;
        _adjustingScroll = YES;
        [self renderTurns:turns];
        [_panel.contentView layoutSubtreeIfNeeded];
        if (_following && !_searchActive) [self scrollToBottom];
        if (_searchActive) [self scrollToCurrentMatch];
        _adjustingScroll = NO;
    }
    _emptyState.hidden = turns.count > 0 || _showingArchiveSearch;
    _backToLive.hidden = _following || [self isAtBottom] || _searchActive;
}

@end
