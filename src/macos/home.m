#import "home.h"
#import "theme.h"
#import "strings.h"
#import "history.h"
#include <math.h>

@interface AscoltoHomeDocument : NSView
@end
@implementation AscoltoHomeDocument
- (BOOL)isFlipped { return YES; }
@end

@interface AscoltoHomeBackground : NSView
@end
@implementation AscoltoHomeBackground
- (BOOL)isOpaque { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [AscoltoTheme.surface setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
}
@end

@interface AscoltoWaveformView : NSView
@property (nonatomic, assign) BOOL active;
@property (nonatomic, strong) NSTimer* timer;
@property (nonatomic, assign) CGFloat phase;
@end
@implementation AscoltoWaveformView
- (void)start {
    if (self.timer) return;
    __weak AscoltoWaveformView* weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:0.18 repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        AscoltoWaveformView* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.phase += 1;
        [strongSelf setNeedsDisplay:YES];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)stop {
    [self.timer invalidate];
    self.timer = nil;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[AscoltoTheme accent] setFill];
    NSInteger bars = 11;
    CGFloat width = 5, spacing = 11;
    CGFloat height = 44;
    for (NSInteger index = 0; index < bars; index++) {
        CGFloat wave = self.active ? sin(self.phase * 0.7 + index * 0.9) : sin(index * 0.9);
        CGFloat scale = self.active ? 0.35 + 0.65 * fabs(wave) : 0.18 + 0.12 * fabs(wave);
        NSRectFill(NSMakeRect((CGFloat)index * spacing, (height - height * scale) / 2, width, height * scale));
    }
}
@end

@interface AscoltoHomeCard : NSView
@property (nonatomic, strong) NSStackView* body;
@property (nonatomic, strong) NSTextField* heading;
@end
@implementation AscoltoHomeCard
- (instancetype)initWithTitle:(NSString*)title accessory:(NSView*)accessory {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 14.0;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* heading = [AscoltoTheme label:title font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    heading.hidden = title.length == 0;
    self.heading = heading;
    NSStackView* header = [NSStackView stackViewWithViews:@[heading]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    [header setContentHuggingPriority:2 forOrientation:NSLayoutConstraintOrientationHorizontal];
    if (accessory) {
        NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
        [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [header addArrangedSubview:spacer];
        [header addArrangedSubview:accessory];
    }
    _body = [[NSStackView alloc] initWithFrame:NSZeroRect];
    _body.orientation = NSUserInterfaceLayoutOrientationVertical;
    _body.alignment = NSLayoutAttributeLeading;
    _body.spacing = 8;
    NSStackView* layout = [NSStackView stackViewWithViews:@[header, _body]];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 12;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
        [layout.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20],
        [layout.topAnchor constraintEqualToAnchor:self.topAnchor constant:18],
        [layout.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-18],
        [header.widthAnchor constraintEqualToAnchor:layout.widthAnchor],
        [_body.widthAnchor constraintEqualToAnchor:layout.widthAnchor],
    ]];
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:14 yRadius:14];
    [[AscoltoTheme card] setFill];
    [path fill];
}
@end

@interface AscoltoPermissionRow : NSView
@property (nonatomic, strong) NSView* icon;
@property (nonatomic, strong) NSTextField* name;
@property (nonatomic, strong) NSTextField* status;
- (void)updateName:(NSString*)name state:(NSInteger)state;
@end
@implementation AscoltoPermissionRow
- (instancetype)init {
    self = [super initWithFrame:NSZeroRect];
    _icon = [[NSView alloc] initWithFrame:NSZeroRect];
    _icon.translatesAutoresizingMaskIntoConstraints = NO;
    _name = [AscoltoTheme label:@"" font:[AscoltoTheme mediumFontOfSize:12] color:AscoltoTheme.ink];
    _status = [AscoltoTheme label:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    NSStackView* row = [NSStackView stackViewWithViews:@[_icon, _name]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 10;
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row addArrangedSubview:spacer];
    [row addArrangedSubview:_status];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor],
        [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_icon.widthAnchor constraintEqualToConstant:28],
    ]];
    return self;
}
- (void)updateName:(NSString*)name state:(NSInteger)state {
    self.name.stringValue = name ?: @"";
    AscoltoTone tone = AscoltoToneNeutral;
    NSString* text = ASTR(@"Not determined");
    if (state == 2) { tone = AscoltoToneSuccess; text = ASTR(@"Granted"); }
    else if (state == 1) { tone = AscoltoToneRequired; text = ASTR(@"Not granted"); }
    for (NSView* view in self.icon.subviews.copy) [view removeFromSuperview];
    NSString* symbol = state == 2 ? @"checkmark" : state == 1 ? @"exclamationmark" : @"minus";
    NSView* badge = [AscoltoTheme statusBadge:tone symbol:symbol];
    [self.icon addSubview:badge];
    [NSLayoutConstraint activateConstraints:@[
        [badge.leadingAnchor constraintEqualToAnchor:self.icon.leadingAnchor],
        [badge.topAnchor constraintEqualToAnchor:self.icon.topAnchor],
    ]];
    self.status.stringValue = text;
    self.status.textColor = [AscoltoTheme toneInk:tone];
}
@end

@interface AscoltoHomeViewController ()
@property (nonatomic, strong) AscoltoStatusPill* statusPill;
@property (nonatomic, strong) NSTextField* heroTitle;
@property (nonatomic, strong) NSTextField* heroSubtitle;
@property (nonatomic, strong) NSTextField* heroTimer;
@property (nonatomic, strong) AscoltoWaveformView* waveform;
@property (nonatomic, strong) NSButton* primaryButton;
@property (nonatomic, strong) NSButton* pauseButton;
@property (nonatomic, strong) NSButton* setupButton;
@property (nonatomic, strong) NSStackView* timerRow;
@property (nonatomic, strong) NSButton* liveToggle;
@property (nonatomic, strong) AscoltoHomeCard* liveCard;
@property (nonatomic, strong) NSTextField* liveStatus;
@property (nonatomic, strong) NSTextField* livePhrase;
@property (nonatomic, strong) NSTextField* liveTranslation;
@property (nonatomic, strong) AscoltoHomeCard* lastCallCard;
@property (nonatomic, strong) NSTextField* lastCallTitle;
@property (nonatomic, strong) NSTextField* lastCallMeta;
@property (nonatomic, strong) NSTextField* lastCallSnippet;
@property (nonatomic, strong) NSButton* lastCallAction;
@property (nonatomic, strong) AscoltoHomeCard* permissionsCard;
@property (nonatomic, strong) NSTextField* permissionsCardTitle;
@property (nonatomic, strong) NSArray<AscoltoPermissionRow*>* permissionRows;
@property (nonatomic, strong) AscoltoHomeCard* aiCard;
@property (nonatomic, strong) AscoltoStatusPill* aiStatus;
@property (nonatomic, strong) NSTextField* aiDetail;
@property (nonatomic, strong) NSTextField* aiHint;
@property (nonatomic, strong) NSTextField* missingTitle;
@property (nonatomic, strong) NSTextField* missingBody;
@property (nonatomic, strong) AscoltoCallRecord* lastCall;
@property (nonatomic, strong) NSTimer* refreshTimer;
@property (nonatomic, strong) NSTimer* callsTimer;
@end

@implementation AscoltoHomeViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    self.view = [[AscoltoHomeBackground alloc] initWithFrame:NSMakeRect(0, 0, 800, 700)];
    [self buildInterface];
    return self;
}

- (void)viewWillAppear {
    [super viewWillAppear];
    [self startTimer];
}

- (void)viewDidDisappear {
    [super viewDidDisappear];
    [self stopRefreshing];
}

- (void)startTimer {
    if (self.refreshTimer) return;
    __weak AscoltoHomeViewController* weakSelf = self;
    self.refreshTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        [weakSelf refresh];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.refreshTimer forMode:NSRunLoopCommonModes];
    [self reloadLastCall];
    __weak AscoltoHomeViewController* callsSelf = self;
    self.callsTimer = [NSTimer timerWithTimeInterval:20.0 repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        [callsSelf reloadLastCall];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.callsTimer forMode:NSRunLoopCommonModes];
}

- (void)stopRefreshing {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    [self.callsTimer invalidate];
    self.callsTimer = nil;
    [self.waveform stop];
}

- (void)reloadLastCall {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSString* config = values[@"configPath"];
    if (!config.length) return;
    __weak AscoltoHomeViewController* weakSelf = self;
    AscoltoLoadRecentCalls(config, 1, ^(NSArray<AscoltoCallRecord*>* calls) {
        AscoltoHomeViewController* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.lastCall = calls.firstObject;
        [strongSelf refresh];
    });
}

- (NSTextField*)text:(NSString*)text font:(NSFont*)font color:(NSColor*)color {
    return [AscoltoTheme label:text font:font color:color];
}

- (NSButton*)actionButton:(NSString*)title selector:(SEL)selector primary:(BOOL)primary {
    AscoltoButton* button = [AscoltoButton title:title style:primary ? AscoltoButtonStylePrimary : AscoltoButtonStylePlain target:self action:selector];
    [button.heightAnchor constraintEqualToConstant:32].active = YES;
    [button.widthAnchor constraintGreaterThanOrEqualToConstant:110].active = YES;
    return button;
}

- (void)buildInterface {
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:self.view.bounds];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    NSView* document = [[AscoltoHomeDocument alloc] initWithFrame:NSMakeRect(0, 0, 850, 900)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor].active = YES;

    NSStackView* content = [[NSStackView alloc] initWithFrame:NSZeroRect];
    content.orientation = NSUserInterfaceLayoutOrientationVertical;
    content.alignment = NSLayoutAttributeLeading;
    content.spacing = 16;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:document.leadingAnchor constant:24],
        [content.trailingAnchor constraintEqualToAnchor:document.trailingAnchor constant:-24],
        [content.topAnchor constraintEqualToAnchor:document.topAnchor constant:20],
        [content.bottomAnchor constraintEqualToAnchor:document.bottomAnchor constant:-24],
    ]];

    NSTextField* title = [self text:ASTR(@"Home") font:[AscoltoTheme semiboldFontOfSize:24] color:AscoltoTheme.ink];
    self.statusPill = [AscoltoTheme statusPill:@"" tone:AscoltoToneNeutral];
    [self.statusPill.widthAnchor constraintGreaterThanOrEqualToConstant:96].active = YES;
    NSView* headerSpacer = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView* header = [NSStackView stackViewWithViews:@[title, headerSpacer, self.statusPill]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.spacing = 12;
    [headerSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addArrangedSubview:header];
    [header.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;

    NSView* topRule = [AscoltoTheme ruleView];
    [topRule.heightAnchor constraintEqualToConstant:1].active = YES;
    [content addArrangedSubview:topRule];
    [topRule.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;

    /* Hero */
    AscoltoHomeCard* hero = [[AscoltoHomeCard alloc] initWithTitle:@"" accessory:nil];
    self.heroTitle = [self text:ASTR(@"Ready") font:[AscoltoTheme semiboldFontOfSize:22] color:AscoltoTheme.ink];
    self.heroSubtitle = [self text:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.heroTimer = [self text:@"00:00" font:[AscoltoTheme semiboldFontOfSize:20] color:AscoltoTheme.accent];
    self.waveform = [[AscoltoWaveformView alloc] initWithFrame:NSMakeRect(0, 0, 116, 44)];
    self.waveform.translatesAutoresizingMaskIntoConstraints = NO;
    [self.waveform.widthAnchor constraintEqualToConstant:116].active = YES;
    [self.waveform.heightAnchor constraintEqualToConstant:44].active = YES;
    NSView* timerSpacer = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView* timerRow = [NSStackView stackViewWithViews:@[self.heroTimer, self.waveform, timerSpacer]];
    timerRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    timerRow.spacing = 12;
    [timerSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.timerRow = timerRow;
    self.primaryButton = [self actionButton:ASTR(@"Start transcription") selector:@selector(startStop:) primary:YES];
    self.pauseButton = [self actionButton:ASTR(@"Pause") selector:@selector(pause:) primary:NO];
    self.pauseButton.hidden = YES;
    [hero.body addArrangedSubview:self.heroTitle];
    [hero.body addArrangedSubview:self.heroSubtitle];
    [hero.body addArrangedSubview:timerRow];
    self.setupButton = [self actionButton:ASTR(@"Open settings") selector:@selector(openSettings:) primary:NO];
    self.setupButton.hidden = YES;
    NSView* actionSpacer = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView* heroActions = [NSStackView stackViewWithViews:@[self.pauseButton, self.primaryButton, self.setupButton, actionSpacer]];
    heroActions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    heroActions.spacing = 8;
    [actionSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [hero.body addArrangedSubview:heroActions];
    [timerRow.widthAnchor constraintEqualToAnchor:hero.body.widthAnchor].active = YES;
    [heroActions.widthAnchor constraintEqualToAnchor:hero.body.widthAnchor].active = YES;
    [content addArrangedSubview:hero];
    [hero.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;

    /* Live translation + last call */
    self.liveCard = [[AscoltoHomeCard alloc] initWithTitle:ASTR(@"Live translation") accessory:nil];
    self.liveStatus = [self text:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.livePhrase = [self text:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.livePhrase.maximumNumberOfLines = 2;
    self.liveTranslation = [self text:@"" font:[AscoltoTheme mediumFontOfSize:13] color:AscoltoTheme.ink];
    self.liveTranslation.maximumNumberOfLines = 3;
    NSButton* liveToggle = [NSButton checkboxWithTitle:ASTR(@"Live translation") target:self action:@selector(toggleLive:)];
    liveToggle.font = [AscoltoTheme mediumFontOfSize:13];
    NSButton* openPanel = [self actionButton:ASTR(@"Open panel") selector:@selector(openPanel:) primary:NO];
    NSTextField* liveHint = [self text:ASTR(@"Turn it on when the call is in English.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    [self.liveCard.body addArrangedSubview:liveToggle];
    [self.liveCard.body addArrangedSubview:liveHint];
    [self.liveCard.body addArrangedSubview:self.liveStatus];
    [self.liveCard.body addArrangedSubview:self.livePhrase];
    [self.liveCard.body addArrangedSubview:self.liveTranslation];
    [self.liveCard.body addArrangedSubview:openPanel];
    self.liveToggle = liveToggle;

    self.lastCallCard = [[AscoltoHomeCard alloc] initWithTitle:ASTR(@"Last call") accessory:nil];
    self.lastCallTitle = [self text:ASTR(@"No calls yet") font:[AscoltoTheme mediumFontOfSize:15] color:AscoltoTheme.ink];
    self.lastCallMeta = [self text:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.lastCallSnippet = [self text:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.lastCallSnippet.maximumNumberOfLines = 3;
    self.lastCallAction = [self actionButton:ASTR(@"Open transcript") selector:@selector(openLastTranscript:) primary:NO];
    self.lastCallAction.hidden = YES;
    [self.lastCallCard.body addArrangedSubview:self.lastCallTitle];
    [self.lastCallCard.body addArrangedSubview:self.lastCallMeta];
    [self.lastCallCard.body addArrangedSubview:self.lastCallSnippet];
    [self.lastCallCard.body addArrangedSubview:self.lastCallAction];

    NSStackView* firstRow = [NSStackView stackViewWithViews:@[self.liveCard, self.lastCallCard]];
    firstRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    firstRow.alignment = NSLayoutAttributeTop;
    firstRow.spacing = 16;
    firstRow.distribution = NSStackViewDistributionFill;
    [self.liveCard.widthAnchor constraintEqualToAnchor:firstRow.widthAnchor multiplier:0.58].active = YES;
    [content addArrangedSubview:firstRow];
    [firstRow.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;

    /* Permissions + AI */
    self.permissionsCard = [[AscoltoHomeCard alloc] initWithTitle:ASTR(@"What is missing") accessory:nil];
    self.permissionsCardTitle = self.permissionsCard.heading;
    NSMutableArray<AscoltoPermissionRow*>* rows = [NSMutableArray array];
    for (NSInteger index = 0; index < 4; index++) {
        AscoltoPermissionRow* row = [[AscoltoPermissionRow alloc] init];
        [rows addObject:row];
        [self.permissionsCard.body addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:self.permissionsCard.body.widthAnchor].active = YES;
    }
    self.permissionRows = rows;

    self.aiCard = [[AscoltoHomeCard alloc] initWithTitle:ASTR(@"AI recaps") accessory:nil];
    self.aiStatus = [AscoltoTheme statusPill:@"" tone:AscoltoToneNeutral];
    self.aiDetail = [self text:@"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.aiHint = [self text:ASTR(@"The summary arrives at the end of the call.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.aiHint.maximumNumberOfLines = 3;
    [self.aiCard.body addArrangedSubview:self.aiStatus];
    [self.aiCard.body addArrangedSubview:self.aiDetail];
    [self.aiCard.body addArrangedSubview:self.aiHint];
    [self.aiStatus.widthAnchor constraintGreaterThanOrEqualToConstant:78].active = YES;

    NSStackView* secondRow = [NSStackView stackViewWithViews:@[self.permissionsCard, self.aiCard]];
    secondRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    secondRow.alignment = NSLayoutAttributeTop;
    secondRow.spacing = 16;
    [self.permissionsCard.widthAnchor constraintEqualToAnchor:secondRow.widthAnchor multiplier:0.58].active = YES;
    [content addArrangedSubview:secondRow];
    [secondRow.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;

    [self refresh];
    [self startTimer];
}

- (void)refresh {
    [self startTimer];
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    if (![values isKindOfClass:NSDictionary.class]) values = @{};
    NSInteger state = [values[@"state"] integerValue];
    BOOL recording = state == 1 || state == 2 || state == 3 || state == 4;
    BOOL paused = [values[@"paused"] boolValue];
    BOOL busy = [values[@"busy"] boolValue];
    NSString* language = values[@"language"] ?: @"";

    AscoltoTone heroTone = recording ? AscoltoToneSuccess : [values[@"setupIncomplete"] boolValue] ? AscoltoToneOptional : AscoltoToneSuccess;
    [self.statusPill setText:recording ? ASTR(@"Listening") : [values[@"setupIncomplete"] boolValue] ? ASTR(@"Setup incomplete") : ASTR(@"Ready") tone:heroTone];

    self.heroTitle.stringValue = recording ? (paused ? ASTR(@"Pause") : ASTR(@"Listening")) : ASTR(@"Ready for a call");
    NSString* subtitle = [values[@"callTitle"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    self.heroSubtitle.stringValue = recording && subtitle.length ? subtitle
        : [values[@"autoMonitoring"] boolValue] ? ASTR(@"Automatic monitoring is on") : ASTR(@"Start manually");
    NSInteger elapsed = [values[@"elapsed"] integerValue];
    self.heroTimer.stringValue = [NSString stringWithFormat:@"%02ld:%02ld", (long)(elapsed / 60), (long)(elapsed % 60)];
    self.waveform.active = recording && !paused;
    if (self.waveform.active) [self.waveform start]; else [self.waveform stop];
    self.primaryButton.title = recording ? ASTR(@"Stop") : ASTR(@"Start transcription");
    self.primaryButton.enabled = !busy;
    self.pauseButton.hidden = !recording;
    self.pauseButton.title = paused ? ASTR(@"Continue") : ASTR(@"Pause");
    self.pauseButton.enabled = !busy;
    BOOL setupIncomplete = [values[@"setupIncomplete"] boolValue];
    self.setupButton.hidden = !setupIncomplete;
    self.timerRow.hidden = !recording;

    BOOL allGranted = [values[@"micPermission"] integerValue] == 2 && [values[@"sysPermission"] integerValue] == 2;
    self.permissionsCardTitle.stringValue = allGranted ? ASTR(@"Permissions") : ASTR(@"What is missing");
    BOOL live = [values[@"liveEnabled"] boolValue];
    self.liveToggle.state = live ? NSControlStateValueOn : NSControlStateValueOff;
    NSString* liveStatus = values[@"liveStatus"];
    if (![liveStatus isKindOfClass:NSString.class] || !liveStatus.length) liveStatus = live ? ASTR(@"Active (feminine)") : ASTR(@"Not active");
    self.liveStatus.stringValue = liveStatus;
    self.livePhrase.stringValue = values[@"livePhrase"] ?: @"";
    self.liveTranslation.stringValue = values[@"liveTranslation"] ?: @"";
    self.livePhrase.hidden = !self.livePhrase.stringValue.length;
    self.liveTranslation.hidden = !self.liveTranslation.stringValue.length;

    if (self.lastCall) {
        self.lastCallTitle.stringValue = self.lastCall.title;
        NSString* participants = self.lastCall.participants == 1 ? ASTR(@"1 participant")
            : [NSString stringWithFormat:@"%@ %@", [self.lastCall participantsText], ASTR(@"participants")];
        self.lastCallMeta.stringValue = [NSString stringWithFormat:ASTR(@"%@ · %@ · %@"),
            self.lastCall.started ? [NSDateFormatter localizedStringFromDate:self.lastCall.started dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterNoStyle] : @"—",
            [self.lastCall durationText], participants];
        self.lastCallSnippet.stringValue = self.lastCall.snippet ?: @"";
        self.lastCallSnippet.hidden = !self.lastCallSnippet.stringValue.length;
        self.lastCallAction.hidden = !self.lastCall.transcriptPath.length;
    } else {
        self.lastCallTitle.stringValue = ASTR(@"No calls yet");
        self.lastCallMeta.stringValue = ASTR(@"Ascolto is listening: your first call will appear here.");
        self.lastCallSnippet.stringValue = @"";
        self.lastCallSnippet.hidden = YES;
        self.lastCallAction.hidden = YES;
    }

    NSArray* names = @[ASTR(@"Microphone"), ASTR(@"System audio"), ASTR(@"Accessibility"), ASTR(@"Calendar")];
    NSArray* states = @[values[@"micPermission"] ?: @0, values[@"sysPermission"] ?: @0, values[@"axPermission"] ?: @0, values[@"calendarPermission"] ?: @0];
    for (NSUInteger index = 0; index < self.permissionRows.count; index++) {
        [self.permissionRows[index] updateName:names[index] state:[states[index] integerValue]];
    }

    BOOL ai = [values[@"aiActive"] boolValue];
    [self.aiStatus setText:ai ? ASTR(@"Active (plural)") : ASTR(@"Not configured") tone:ai ? AscoltoToneSuccess : AscoltoToneOptional];
    self.aiDetail.stringValue = values[@"aiLabel"] ?: @"";
    self.aiHint.stringValue = ai ? ASTR(@"The summary arrives at the end of the call.") : ASTR(@"Disable or change the provider in settings.");
    (void)language;
}

- (void)startStop:(id)sender { (void)sender; if (self.toggleRecording) self.toggleRecording(); }
- (void)pause:(id)sender { (void)sender; if (self.togglePause) self.togglePause(); }
- (void)toggleLive:(NSButton*)sender { (void)sender; if (self.toggleLiveTranslation) self.toggleLiveTranslation(); }
- (void)openPanel:(id)sender { (void)sender; if (self.openLivePanel) self.openLivePanel(); }
- (void)openSettings:(id)sender { (void)sender; if (self.openSettings) self.openSettings(); }
- (void)openLastTranscript:(id)sender {
    (void)sender;
    if (self.lastCall.transcriptPath.length && self.openPath) self.openPath(self.lastCall.transcriptPath);
}

@end
