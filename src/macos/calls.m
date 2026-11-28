#import "calls.h"
#import "theme.h"
#import "strings.h"
#import "history.h"
#include "ascolto.h"

/* Top-left origin so the list starts at the top of the scroll area. */
@interface AscoltoCallsDocument : NSView
@end
@implementation AscoltoCallsDocument
- (BOOL)isFlipped { return YES; }
@end

@interface AscoltoCallsBackground : NSView
@end
@implementation AscoltoCallsBackground
- (BOOL)isOpaque { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [AscoltoTheme.screen setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
}
@end

static NSString* ascolto_status_text(AscoltoCallRecord* record) {
    if (record.recapPath.length) return ASTR(@"Recap ready");
    if (record.translationPath.length) return ASTR(@"Translated");
    if (record.transcriptPath.length) return ASTR(@"Transcribed");
    return ASTR(@"Audio only");
}

/* One call: title first, then duration, participants and state. Only the
 * audio-only state carries a colour. */
@interface AscoltoCallCardView : NSView
@property (nonatomic, strong) AscoltoCallRecord* record;
@property (nonatomic, copy) void (^selection)(AscoltoCallRecord* record);
- (instancetype)initWithRecord:(AscoltoCallRecord*)record time:(NSString*)time;
@end
@implementation AscoltoCallCardView
- (instancetype)initWithRecord:(AscoltoCallRecord*)record time:(NSString*)time {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    _record = record;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.identifier = [NSString stringWithFormat:@"call:%lld", (long long)record.sessionID];
    self.toolTip = record.title;
    self.accessibilityRole = NSAccessibilityButtonRole;

    NSTextField* title = [AscoltoTheme label:record.title font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
    title.maximumNumberOfLines = 1;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.cell.truncatesLastVisibleLine = YES;

    NSString* status = ascolto_status_text(record);
    NSString* participants = record.participants == 1 ? ASTR(@"1 participant")
        : [NSString stringWithFormat:@"%@ %@", [record participantsText], ASTR(@"participants")];
    NSString* metaText = [NSString stringWithFormat:@"%@ · %@ · %@", [record durationText], participants, status];
    NSMutableAttributedString* meta = [[NSMutableAttributedString alloc] initWithString:metaText
        attributes:@{NSFontAttributeName: [AscoltoTheme captionFont], NSForegroundColorAttributeName: AscoltoTheme.muted}];
    if (!record.recapPath.length && !record.translationPath.length && !record.transcriptPath.length) {
        [meta addAttribute:NSForegroundColorAttributeName value:[AscoltoTheme toneInk:AscoltoToneOptional]
                     range:[metaText rangeOfString:status options:NSBackwardsSearch]];
    }
    NSTextField* metaLabel = [NSTextField labelWithString:@""];
    metaLabel.attributedStringValue = meta;
    metaLabel.maximumNumberOfLines = 1;
    metaLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    NSTextField* timeLabel = [AscoltoTheme label:time font:[AscoltoTheme mediumFontOfSize:12] color:AscoltoTheme.muted];
    timeLabel.alignment = NSTextAlignmentRight;
    [timeLabel setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [timeLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    /* The time sits on the title line, as in the v2 cards. */
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* titleRow = [NSStackView stackViewWithViews:@[title, spacer, timeLabel]];
    titleRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    titleRow.alignment = NSLayoutAttributeCenterY;
    titleRow.spacing = 12;
    titleRow.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView* text = [NSStackView stackViewWithViews:@[titleRow, metaLabel]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 3;
    text.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:text];
    [NSLayoutConstraint activateConstraints:@[
        [text.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
        [text.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20],
        [text.topAnchor constraintEqualToAnchor:self.topAnchor constant:9],
        [text.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-10],
        [titleRow.widthAnchor constraintEqualToAnchor:text.widthAnchor],
    ]];
    self.accessibilityLabel = record.title;
    self.accessibilityValue = metaText;
    NSClickGestureRecognizer* click = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(selected:)];
    [self addGestureRecognizer:click];
    return self;
}
- (void)selected:(id)sender {
    (void)sender;
    if (self.selection) self.selection(self.record);
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:16 yRadius:16];
    [[AscoltoTheme card] setFill];
    [path fill];
    [[AscoltoTheme rule] setStroke];
    path.lineWidth = 1;
    [path stroke];
}
@end

@interface AscoltoCallsViewController () <NSTextFieldDelegate>
@property (nonatomic, strong) NSView* listPage;
@property (nonatomic, strong) NSStackView* listStack;
@property (nonatomic, strong) NSTextField* search;
@property (nonatomic, strong) AscoltoFillView* banner;
@property (nonatomic, strong) NSTextField* bannerTitle;
@property (nonatomic, strong) NSTextField* bannerBody;
@property (nonatomic, strong) AscoltoButton* setupButton;
@property (nonatomic, strong) NSView* detailContainer;
@property (nonatomic, strong) NSArray<AscoltoCallRecord*>* calls;
@property (nonatomic, strong) NSArray<NSString*>* haystacks;
@property (nonatomic, strong) AscoltoCallRecord* selected;
@property (nonatomic, strong) NSTimer* setupTimer;
@property (nonatomic, strong) NSDateFormatter* mediumDateFormatter;
@property (nonatomic, strong) NSDateFormatter* shortDateFormatter;
@property (nonatomic, strong) NSDateFormatter* shortTimeFormatter;
@property (nonatomic, strong) NSDateFormatter* weekdayFormatter;
@property (nonatomic, strong) NSDateFormatter* weekTimeFormatter;
@property (nonatomic, strong) NSDateFormatter* groupKeyFormatter;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) NSInteger detailTab;
@property (nonatomic, strong) NSNumber* detailCallID;
@end

@implementation AscoltoCallsViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    self.view = [[AscoltoCallsBackground alloc] initWithFrame:NSMakeRect(0, 0, 800, 700)];
    [self buildInterface];
    [self buildFormatters];
    return self;
}

/* One set of formatters: search haystacks and visible dates always agree. */
- (void)buildFormatters {
    self.mediumDateFormatter = [NSDateFormatter new];
    self.mediumDateFormatter.dateStyle = NSDateFormatterMediumStyle;
    self.mediumDateFormatter.timeStyle = NSDateFormatterNoStyle;
    self.shortDateFormatter = [NSDateFormatter new];
    self.shortDateFormatter.dateStyle = NSDateFormatterShortStyle;
    self.shortDateFormatter.timeStyle = NSDateFormatterNoStyle;
    self.shortTimeFormatter = [NSDateFormatter new];
    self.shortTimeFormatter.dateStyle = NSDateFormatterNoStyle;
    self.shortTimeFormatter.timeStyle = NSDateFormatterShortStyle;
    self.weekdayFormatter = [NSDateFormatter new];
    self.weekdayFormatter.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"EEEE" options:0 locale:nil];
    self.weekTimeFormatter = [NSDateFormatter new];
    self.weekTimeFormatter.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"EEE HH:mm" options:0 locale:nil];
    self.groupKeyFormatter = [NSDateFormatter new];
    self.groupKeyFormatter.dateFormat = @"yyyy-MM-dd";
}

- (void)viewWillAppear {
    [super viewWillAppear];
    [self reload];
}

- (void)stopLoading {
    self.loading = NO;
    [self.setupTimer invalidate];
    self.setupTimer = nil;
}

- (NSInteger)missingRequiredPermissions {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSInteger missing = 0;
    if ([values[@"micPermission"] integerValue] != ASCOLTO_PERMISSION_GRANTED) missing++;
    if ([values[@"sysPermission"] integerValue] != ASCOLTO_PERMISSION_GRANTED) missing++;
    return missing;
}

/* Copy that is created once, not per row, follows a language change. */
- (void)applyCopy {
    self.search.placeholderString = ASTR(@"Search calls");
    self.search.placeholderAttributedString = [[NSAttributedString alloc] initWithString:ASTR(@"Search calls")
        attributes:@{NSFontAttributeName: self.search.font, NSForegroundColorAttributeName: AscoltoTheme.muted}];
    self.search.accessibilityLabel = ASTR(@"Search calls");
    self.bannerTitle.stringValue = ASTR(@"Complete setup");
    if (![self.setupButton.title isEqual:ASTR(@"Open settings")]) self.setupButton.title = ASTR(@"Open settings");
}

- (void)refreshSetup {
    [self applyCopy];
    NSInteger missing = [self missingRequiredPermissions];
    self.banner.hidden = missing == 0;
    if (!missing) return;
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    BOOL microphone = [values[@"micPermission"] integerValue] != ASCOLTO_PERMISSION_GRANTED;
    BOOL systemAudio = [values[@"sysPermission"] integerValue] != ASCOLTO_PERMISSION_GRANTED;
    self.bannerBody.stringValue = microphone && systemAudio ? ASTR(@"Microphone and system audio are missing.")
        : microphone ? ASTR(@"Microphone is missing. Without it Ascolto cannot transcribe your voice.")
        : ASTR(@"System audio is missing. You can start with microphone only.");
    self.banner.accessibilityLabel = [NSString stringWithFormat:@"%@. %@", self.bannerTitle.stringValue, self.bannerBody.stringValue];
}

- (void)buildInterface {
    /* Call page: title, setup banner, search pill and the grouped list. */
    self.listPage = [[NSView alloc] initWithFrame:NSZeroRect];
    self.listPage.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.listPage];
    [NSLayoutConstraint activateConstraints:@[
        [self.listPage.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.listPage.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.listPage.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.listPage.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    NSStackView* layout = [[NSStackView alloc] initWithFrame:NSZeroRect];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 14;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.listPage addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.listPage.leadingAnchor constant:32],
        [layout.trailingAnchor constraintEqualToAnchor:self.listPage.trailingAnchor constant:-32],
        [layout.topAnchor constraintEqualToAnchor:self.listPage.topAnchor constant:26],
        [layout.bottomAnchor constraintEqualToAnchor:self.listPage.bottomAnchor constant:-20],
    ]];

    NSTextField* title = [AscoltoTheme label:ASTR(@"Call") font:[AscoltoTheme semiboldFontOfSize:24] color:AscoltoTheme.ink];
    [layout addArrangedSubview:title];
    [title.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [layout setCustomSpacing:18 afterView:title];

    /* Setup banner: only while a required permission is missing. */
    self.banner = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    self.banner.fillColor = [AscoltoTheme toneFill:AscoltoToneOptional];
    self.banner.cornerRadius = 14;
    self.banner.translatesAutoresizingMaskIntoConstraints = NO;
    self.bannerTitle = [AscoltoTheme label:ASTR(@"Complete setup") font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
    self.bannerBody = [AscoltoTheme label:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.bannerBody.maximumNumberOfLines = 2;
    NSStackView* bannerText = [NSStackView stackViewWithViews:@[self.bannerTitle, self.bannerBody]];
    bannerText.orientation = NSUserInterfaceLayoutOrientationVertical;
    bannerText.alignment = NSLayoutAttributeLeading;
    bannerText.spacing = 2;
    AscoltoButton* setup = [AscoltoButton title:ASTR(@"Open settings") style:AscoltoButtonStylePrimary target:self action:@selector(openSettingsPressed:)];
    [setup.heightAnchor constraintEqualToConstant:34].active = YES;
    [setup.widthAnchor constraintGreaterThanOrEqualToConstant:150].active = YES;
    self.setupButton = setup;
    NSView* bannerSpacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [bannerSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* bannerRow = [NSStackView stackViewWithViews:@[bannerText, bannerSpacer, setup]];
    bannerRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    bannerRow.alignment = NSLayoutAttributeCenterY;
    bannerRow.spacing = 16;
    bannerRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.banner addSubview:bannerRow];
    [NSLayoutConstraint activateConstraints:@[
        [bannerRow.leadingAnchor constraintEqualToAnchor:self.banner.leadingAnchor constant:20],
        [bannerRow.trailingAnchor constraintEqualToAnchor:self.banner.trailingAnchor constant:-20],
        [bannerRow.topAnchor constraintEqualToAnchor:self.banner.topAnchor constant:14],
        [bannerRow.bottomAnchor constraintEqualToAnchor:self.banner.bottomAnchor constant:-14],
    ]];
    [layout addArrangedSubview:self.banner];
    [self.banner.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [layout setCustomSpacing:40 afterView:self.banner];

    /* Large filled search pill; the field itself stays borderless. */
    AscoltoFillView* searchPill = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    searchPill.fillColor = AscoltoTheme.field;
    searchPill.cornerRadius = 28;
    searchPill.translatesAutoresizingMaskIntoConstraints = NO;
    NSImageView* magnifier = [[NSImageView alloc] initWithFrame:NSZeroRect];
    magnifier.image = [AscoltoTheme symbolNamed:@"magnifyingglass" pointSize:16 weight:NSFontWeightRegular];
    magnifier.contentTintColor = AscoltoTheme.muted;
    magnifier.translatesAutoresizingMaskIntoConstraints = NO;
    self.search = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.search.bordered = NO;
    self.search.drawsBackground = NO;
    self.search.focusRingType = NSFocusRingTypeNone;
    self.search.font = [NSFont systemFontOfSize:16 weight:NSFontWeightRegular];
    self.search.textColor = AscoltoTheme.ink;
    self.search.delegate = self;
    self.search.identifier = @"callSearch";
    self.search.accessibilityLabel = ASTR(@"Search calls");
    self.search.translatesAutoresizingMaskIntoConstraints = NO;
    [searchPill addSubview:magnifier];
    [searchPill addSubview:self.search];
    [NSLayoutConstraint activateConstraints:@[
        [searchPill.heightAnchor constraintEqualToConstant:56],
        [magnifier.leadingAnchor constraintEqualToAnchor:searchPill.leadingAnchor constant:20],
        [magnifier.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [magnifier.widthAnchor constraintEqualToConstant:20],
        [magnifier.heightAnchor constraintEqualToConstant:20],
        [self.search.leadingAnchor constraintEqualToAnchor:magnifier.trailingAnchor constant:14],
        [self.search.trailingAnchor constraintEqualToAnchor:searchPill.trailingAnchor constant:-20],
        [self.search.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
    ]];
    NSClickGestureRecognizer* focusSearch = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(focusSearch:)];
    [searchPill addGestureRecognizer:focusSearch];
    [layout addArrangedSubview:searchPill];
    [searchPill.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;

    self.listStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    self.listStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.listStack.alignment = NSLayoutAttributeLeading;
    self.listStack.spacing = 7;
    self.listStack.translatesAutoresizingMaskIntoConstraints = NO;

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    NSView* document = [[AscoltoCallsDocument alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    [document addSubview:self.listStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.listStack.leadingAnchor constraintEqualToAnchor:document.leadingAnchor],
        [self.listStack.trailingAnchor constraintEqualToAnchor:document.trailingAnchor],
        [self.listStack.topAnchor constraintEqualToAnchor:document.topAnchor],
        [self.listStack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];
    [layout addArrangedSubview:scroll];
    [scroll.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:240].active = YES;
    [scroll setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];

    /* Call detail replaces the list until it is closed. */
    self.detailContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    self.detailContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.detailContainer.hidden = YES;
    [self.view addSubview:self.detailContainer];
    [NSLayoutConstraint activateConstraints:@[
        [self.detailContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:28],
        [self.detailContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-28],
        [self.detailContainer.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:24],
        [self.detailContainer.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-20],
    ]];
    [self refreshSetup];
}

- (void)reload {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSString* config = values[@"configPath"];
    [self startSetupTimer];
    [self refreshSetup];
    if (!config.length) { [self renderCalls:@[]]; return; }
    self.loading = YES;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoLoadRecentCalls(config, 200, ^(NSArray<AscoltoCallRecord*>* calls) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.loading) return;
        strongSelf.loading = NO;
        [strongSelf renderCalls:calls];
    });
}

- (void)startSetupTimer {
    if (self.setupTimer) return;
    __weak AscoltoCallsViewController* weakSelf = self;
    self.setupTimer = [NSTimer timerWithTimeInterval:1.5 repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        [weakSelf refreshSetup];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.setupTimer forMode:NSRunLoopCommonModes];
}

/* Title, every localized date and the committed transcript text are searched;
 * local retranscription versions are part of their source call. */
- (NSString*)haystackForRecord:(AscoltoCallRecord*)call {
    NSMutableString* text = [NSMutableString stringWithString:call.title ?: @""];
    if (call.transcriptText.length) [text appendFormat:@" %@", call.transcriptText];
    if (call.started) {
        [text appendFormat:@" %@ %@ %@ %@", [self.mediumDateFormatter stringFromDate:call.started],
            [self.shortDateFormatter stringFromDate:call.started], [self.shortTimeFormatter stringFromDate:call.started],
            [self.weekdayFormatter stringFromDate:call.started]];
        NSCalendar* calendar = NSCalendar.currentCalendar;
        if ([calendar isDateInToday:call.started]) [text appendFormat:@" %@", ASTR(@"Today")];
        else if ([calendar isDateInYesterday:call.started]) [text appendFormat:@" %@", ASTR(@"Yesterday")];
    }
    return text.lowercaseString;
}

- (void)renderCalls:(NSArray<AscoltoCallRecord*>*)calls {
    self.calls = calls;
    NSMutableArray<NSString*>* haystacks = [NSMutableArray arrayWithCapacity:calls.count];
    for (AscoltoCallRecord* call in calls) [haystacks addObject:[self haystackForRecord:call]];
    self.haystacks = haystacks;
    [self renderList];
}

- (NSArray<AscoltoCallRecord*>*)filtered {
    NSString* query = [self.search.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if (!query.length) return self.calls ?: @[];
    NSArray<NSString*>* terms = [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray<AscoltoCallRecord*>* result = [NSMutableArray array];
    for (NSUInteger index = 0; index < self.calls.count; index++) {
        NSString* haystack = index < self.haystacks.count ? self.haystacks[index] : @"";
        BOOL matches = YES;
        for (NSString* term in terms) {
            if (!term.length) continue;
            if (![haystack containsString:term]) { matches = NO; break; }
        }
        if (matches) [result addObject:self.calls[index]];
    }
    return result;
}

- (NSString*)groupIdentifierForDate:(NSDate*)date {
    if (!date) return @"unknown";
    NSCalendar* calendar = NSCalendar.currentCalendar;
    if ([calendar isDateInToday:date]) return @"today";
    if ([calendar isDateInYesterday:date]) return @"yesterday";
    if ([calendar isDate:date equalToDate:NSDate.date toUnitGranularity:NSCalendarUnitWeekOfYear]) return @"week";
    return [self.groupKeyFormatter stringFromDate:date];
}

- (NSString*)groupTitleForIdentifier:(NSString*)identifier date:(NSDate*)date {
    if ([identifier isEqual:@"today"]) return ASTR(@"Today");
    if ([identifier isEqual:@"yesterday"]) return ASTR(@"Yesterday");
    if ([identifier isEqual:@"week"]) return ASTR(@"This week");
    return date ? [self.mediumDateFormatter stringFromDate:date] : ASTR(@"Unknown call");
}

/* Today and dated groups need only the time; "This week" adds the weekday
 * because its heading names no day. */
- (NSString*)timeTextForDate:(NSDate*)date group:(NSString*)group {
    NSDateFormatter* formatter = [group isEqual:@"week"] ? self.weekTimeFormatter : self.shortTimeFormatter;
    return date ? [formatter stringFromDate:date] : @"—";
}

- (NSView*)groupHeader:(NSString*)identifier title:(NSString*)title {
    NSTextField* label = [AscoltoTheme label:title font:[AscoltoTheme semiboldFontOfSize:12] color:AscoltoTheme.muted];
    label.identifier = [@"group:" stringByAppendingString:identifier];
    NSView* container = [[NSView alloc] initWithFrame:NSZeroRect];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    container.identifier = [@"group:" stringByAppendingString:identifier];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:16],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:container.trailingAnchor],
        [label.topAnchor constraintEqualToAnchor:container.topAnchor constant:6],
        [label.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
    ]];
    return container;
}

- (void)renderList {
    for (NSView* view in self.listStack.arrangedSubviews.copy) {
        [self.listStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    self.listPage.hidden = self.selected != nil;
    self.detailContainer.hidden = self.selected == nil;
    if (self.selected) return;

    NSArray<AscoltoCallRecord*>* visible = [self filtered];
    if (!visible.count) {
        NSString* text = (self.calls.count || self.search.stringValue.length) ? ASTR(@"No call matches this search.")
                                                                           : ASTR(@"No calls yet");
        NSTextField* empty = [AscoltoTheme label:text font:[AscoltoTheme mediumFontOfSize:15] color:AscoltoTheme.muted];
        empty.identifier = @"callListEmpty";
        [self.listStack addArrangedSubview:empty];
        [empty.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
        return;
    }
    NSString* previousGroup = nil;
    NSView* previousCard = nil;
    for (AscoltoCallRecord* call in visible) {
        NSString* group = [self groupIdentifierForDate:call.started];
        if (!previousGroup || ![group isEqual:previousGroup]) {
            NSView* header = [self groupHeader:group title:[self groupTitleForIdentifier:group date:call.started]];
            if (previousCard) [self.listStack setCustomSpacing:13 afterView:previousCard];
            [self.listStack addArrangedSubview:header];
            [header.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
            [self.listStack setCustomSpacing:5 afterView:header];
            previousGroup = group;
        }
        AscoltoCallCardView* card = [[AscoltoCallCardView alloc] initWithRecord:call time:[self timeTextForDate:call.started group:group]];
        __weak AscoltoCallsViewController* weakSelf = self;
        card.selection = ^(AscoltoCallRecord* record) {
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.selected = record;
            [strongSelf renderList];
            [strongSelf renderDetail];
        };
        [self.listStack addArrangedSubview:card];
        [card.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
        previousCard = card;
    }
}

- (void)controlTextDidChange:(NSNotification*)notification {
    (void)notification;
    [self renderList];
}

- (void)focusSearch:(id)sender {
    (void)sender;
    [self.view.window makeFirstResponder:self.search];
}

- (void)openSettingsPressed:(id)sender {
    (void)sender;
    if (self.openSettings) self.openSettings();
}

- (NSString*)detailTextFor:(AscoltoCallRecord*)call tab:(NSInteger)tab {
    if (tab == 0) return AscoltoReadPreview(call.recapPath, 12000) ?: @"";
    if (tab == 1) return AscoltoReadPreview(call.transcriptPath, 12000) ?: @"";
    if (tab == 2) {
        NSString* markdown = call.translationPath.stringByDeletingPathExtension;
        markdown = [markdown stringByAppendingPathExtension:@"md"];
        return AscoltoReadPreview(markdown, 12000) ?: AscoltoReadPreview(call.translationPath, 12000) ?: @"";
    }
    return @"";
}

- (void)renderDetail {
    for (NSView* view in self.detailContainer.subviews.copy) [view removeFromSuperview];
    AscoltoCallRecord* call = self.selected;
    if (!call) return;
    NSStackView* layout = [[NSStackView alloc] initWithFrame:NSZeroRect];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 10;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.detailContainer addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.detailContainer.leadingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:self.detailContainer.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:self.detailContainer.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:self.detailContainer.bottomAnchor],
    ]];
    NSButton* back = [NSButton buttonWithTitle:ASTR(@"‹ Calls") target:self action:@selector(back:)];
    back.bezelStyle = NSBezelStyleInline;
    back.contentTintColor = AscoltoTheme.accent;
    [layout addArrangedSubview:back];
    NSTextField* title = [AscoltoTheme label:call.title font:[AscoltoTheme semiboldFontOfSize:22] color:AscoltoTheme.ink];
    [layout addArrangedSubview:title];
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    NSTextField* meta = [AscoltoTheme label:[NSString stringWithFormat:@"%@ · %@ · %@", call.started ? [formatter stringFromDate:call.started] : @"—", [call durationText], call.transcriptPath.lastPathComponent ?: @""] font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    [layout addArrangedSubview:meta];

    NSSegmentedControl* tabs = [NSSegmentedControl segmentedControlWithLabels:@[ASTR(@"Recap"), @"Transcript", ASTR(@"Live translation"), ASTR(@"Activity & diagnostics")] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(changeTab:)];
    if (![self.detailCallID isEqualToNumber:@(call.sessionID)]) {
        self.detailCallID = @(call.sessionID);
        self.detailTab = call.recapPath.length ? 0 : 1;
    }
    tabs.selectedSegment = self.detailTab;
    [layout addArrangedSubview:tabs];

    NSTextView* preview = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 600, 320)];
    preview.editable = NO;
    preview.drawsBackground = NO;
    preview.font = [AscoltoTheme bodyFont];
    preview.textColor = AscoltoTheme.ink;
    preview.string = [self detailTextFor:call tab:self.detailTab] ?: @"";
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    scroll.documentView = preview;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [layout addArrangedSubview:scroll];
    [scroll.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:300].active = YES;

    NSString* path = self.detailTab == 0 ? call.recapPath : self.detailTab == 1 ? call.transcriptPath : call.translationPath;
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSButton* open = [NSButton buttonWithTitle:ASTR(@"Open transcript") target:self action:@selector(openSelected:)];
    open.bezelStyle = NSBezelStyleRounded;
    open.enabled = path.length > 0;
    NSButton* activity = [NSButton buttonWithTitle:ASTR(@"Activity & diagnostics") target:self action:@selector(activity:)];
    activity.bezelStyle = NSBezelStyleRounded;
    NSButton* folder = [NSButton buttonWithTitle:@"Show folder" target:self action:@selector(openFolder:)];
    folder.bezelStyle = NSBezelStyleRounded;
    NSStackView* actions = [NSStackView stackViewWithViews:@[open, folder, activity, spacer]];
    actions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    actions.spacing = 8;
    [layout addArrangedSubview:actions];
    [actions.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [layout.widthAnchor constraintEqualToAnchor:self.detailContainer.widthAnchor].active = YES;
}

- (void)changeTab:(NSSegmentedControl*)sender {
    if (!self.selected) return;
    self.detailTab = sender.selectedSegment;
    [self renderDetail];
}

- (void)back:(id)sender {
    (void)sender;
    self.selected = nil;
    self.detailCallID = nil;
    [self renderList];
}

- (void)openSelected:(id)sender {
    (void)sender;
    if (!self.selected) return;
    NSInteger tab = self.detailTab;
    NSString* path = tab == 0 ? self.selected.recapPath : tab == 1 ? self.selected.transcriptPath : self.selected.translationPath;
    if (path.length && self.openPath) self.openPath(path);
}

- (void)openFolder:(id)sender {
    (void)sender;
    if (self.selected.folderPath.length && self.openPath) self.openPath(self.selected.folderPath);
}

- (void)activity:(id)sender {
    (void)sender;
    if (self.openActivity) self.openActivity();
}

@end
