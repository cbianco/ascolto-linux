#import "onboarding.h"
#import "theme.h"
#import "strings.h"

@interface AscoltoOnboardingCanvas : NSView
@end
@implementation AscoltoOnboardingCanvas
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [AscoltoTheme.screen setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
}
@end

@interface AscoltoOnboardingController () <NSWindowDelegate>
@property (nonatomic, strong) AscoltoOnboardingCanvas* canvas;
@property (nonatomic, assign) NSInteger step;
@property (nonatomic, assign) CGFloat width;
@property (nonatomic, assign) CGFloat height;
@property (nonatomic, strong) NSSwitch* liveToggle;
@property (nonatomic, strong) NSTimer* timer;
@property (nonatomic, copy) NSString* signature;
@end

@implementation AscoltoOnboardingController

- (instancetype)init {
    NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1080, 720)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (!self) return nil;
    window.title = @"Ascolto";
    window.titleVisibility = NSWindowTitleHidden;
    window.titlebarAppearsTransparent = YES;
    window.styleMask |= NSWindowStyleMaskFullSizeContentView;
    window.backgroundColor = AscoltoTheme.screen;
    window.releasedWhenClosed = NO;
    window.movableByWindowBackground = YES;
    window.delegate = self;
    _canvas = [[AscoltoOnboardingCanvas alloc] initWithFrame:window.contentView.bounds];
    _canvas.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    window.contentView = _canvas;
    self.width = 1080;
    self.height = 720;
    [self render];
    return self;
}

- (void)present {
    self.step = 0;
    const char* preview = getenv("ASCOLTO_ONBOARDING_STEP");
    if (preview && *preview) self.step = MAX(0, MIN(2, atoi(preview)));
    [self render];
    [self.window center];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [self.window makeKeyAndOrderFront:nil];
    self.signature = [self permissionSignature];
    [self startTimer];
}

- (void)startTimer {
    [self.timer invalidate];
    __weak AscoltoOnboardingController* weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        AscoltoOnboardingController* strongSelf = weakSelf;
        if (!strongSelf) return;
        NSString* signature = [strongSelf permissionSignature];
        if ([signature isEqualToString:strongSelf.signature ?: @""]) return;
        strongSelf.signature = signature;
        [strongSelf render];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    [self.timer invalidate];
    self.timer = nil;
    /* The welcome window is not an app window: with it gone, a menu-bar-only
       app must go back to the accessory policy instead of keeping its Dock icon
       and menu bar. A call window still open keeps the regular policy. */
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL visible = NO;
        for (NSWindow* window in NSApp.windows)
            if (window.isVisible && window != self.window) { visible = YES; break; }
        if (!visible) [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    });
}

- (NSString*)permissionSignature {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    return [NSString stringWithFormat:@"%@/%@/%@/%@",
            values[@"microphonePermission"],
            values[@"audioCapturePermission"],
            values[@"accessibilityPermission"],
            values[@"calendarPermission"]];
}

- (void)close {
    [self.timer invalidate];
    self.timer = nil;
    [self.window orderOut:nil];
    [self.window close];
}

- (NSInteger)state:(NSString*)key {
    return [self.snapshot()[key] integerValue];
}

- (CGRect)rect:(CGFloat)x top:(CGFloat)top width:(CGFloat)w height:(CGFloat)h {
    return CGRectMake(x, top, w, h);
}

- (NSTextField*)text:(NSString*)text x:(CGFloat)x top:(CGFloat)top width:(CGFloat)w height:(CGFloat)h
                font:(NSFont*)font color:(NSColor*)color lines:(NSInteger)lines align:(NSTextAlignment)align {
    NSTextField* label = [AscoltoTheme label:text font:font color:color];
    label.frame = [self rect:x top:top width:w height:h];
    label.maximumNumberOfLines = lines;
    label.alignment = align;
    [self.canvas addSubview:label];
    return label;
}

- (AscoltoButton*)button:(NSString*)title style:(AscoltoButtonStyle)style
                       x:(CGFloat)x top:(CGFloat)top width:(CGFloat)w height:(CGFloat)h
                  action:(SEL)action {
    AscoltoButton* button = [AscoltoButton title:title style:style target:self action:action];
    button.frame = [self rect:x top:top width:w height:h];
    [self.canvas addSubview:button];
    return button;
}

- (NSView*)card:(NSRect)frame color:(NSColor*)color radius:(CGFloat)radius border:(BOOL)border {
    AscoltoFillView* view = [[AscoltoFillView alloc] initWithFrame:frame];
    view.fillColor = color;
    view.topLeftOrigin = YES;
    view.cornerRadius = radius;
    view.borderWidth = border ? 1 : 0;
    view.borderColor = border ? AscoltoTheme.rule : nil;
    [self.canvas addSubview:view];
    return view;
}

- (void)progress {
    CGFloat gap = 8, dash = 28;
    CGFloat total = 3 * dash + 2 * gap;
    CGFloat start = (self.width - total) / 2;
    AscoltoFillView* bar = [[AscoltoFillView alloc] initWithFrame:[self rect:start top:34 width:total height:4]];
    bar.topLeftOrigin = YES;
    bar.fillColor = NSColor.clearColor;
    [self.canvas addSubview:bar];
    for (NSInteger index = 0; index < 3; index++) {
        AscoltoFillView* dashView = [[AscoltoFillView alloc] initWithFrame:NSMakeRect((CGFloat)index * (dash + gap), 0, dash, 4)];
        dashView.topLeftOrigin = YES;
        dashView.cornerRadius = 2;
        dashView.fillColor = index <= self.step ? AscoltoTheme.primaryButton : AscoltoTheme.rule;
        [bar addSubview:dashView];
    }
}

- (void)render {
    for (NSView* view in self.canvas.subviews.copy) [view removeFromSuperview];
    [self resizeToWidth:1080 height:720];
    [self progress];
    switch (self.step) {
        case 0: [self renderWelcome]; break;
        case 1: [self renderPermissions]; break;
        case 2:
        default: [self renderLiveTranslation]; break;
    }
}

- (void)resizeToWidth:(CGFloat)width height:(CGFloat)height {
    NSRect frame = self.window.frame;
    if (fabs(frame.size.width - width) < 1 && fabs(frame.size.height - height) < 1) {
        self.width = width; self.height = height;
        self.canvas.frame = NSMakeRect(0, 0, width, height);
        return;
    }
    CGFloat titleBar = self.window.frame.size.height - self.window.contentView.frame.size.height;
    NSRect content = NSMakeRect(frame.origin.x, frame.origin.y + frame.size.height - height - titleBar, width, height + titleBar);
    [self.window setFrame:content display:YES];
    self.width = width;
    self.height = height;
    self.canvas.frame = NSMakeRect(0, 0, width, height);
}

- (void)renderWelcome {
    /* Centered icon tile */
    NSView* iconCard = [self card:[self rect:(self.width - 84) / 2 top:128 width:84 height:84]
                            color:AscoltoTheme.subtle radius:20 border:NO];
    NSString* iconPath = [NSBundle.mainBundle pathForResource:@"Ascolto" ofType:@"icns"];
    if (!iconPath && [NSFileManager.defaultManager fileExistsAtPath:@"assets/ascolto-app-icon.png"]) {
        iconPath = @"assets/ascolto-app-icon.png";
    }
    NSImage* icon = iconPath ? [[NSImage alloc] initWithContentsOfFile:iconPath]
                             : [NSImage imageNamed:NSImageNameApplicationIcon];
    NSImageView* image = [[NSImageView alloc] initWithFrame:NSMakeRect(16, 16, 52, 52)];
    image.image = icon;
    image.imageScaling = NSImageScaleProportionallyUpOrDown;
    [iconCard addSubview:image];

    /* Title and subtitle */
    [self text:ASTR(@"Ascolto transcribes your calls, on your Mac")
             x:140 top:275 width:self.width - 280 height:36
          font:[AscoltoTheme semiboldFontOfSize:26] color:AscoltoTheme.ink lines:1 align:NSTextAlignmentCenter];
    [self text:ASTR(@"Records when a call starts and gives you text and summary.")
             x:140 top:324 width:self.width - 280 height:24
          font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:1 align:NSTextAlignmentCenter];

    /* 3 Cards */
    CGFloat cardWidth = 256;
    CGFloat gap = 16;
    CGFloat totalCardsWidth = 3 * cardWidth + 2 * gap;
    CGFloat startX = (self.width - totalCardsWidth) / 2;
    CGFloat cardTop = 391;
    CGFloat cardHeight = 110;

    NSArray* cards = @[
        @{@"title": ASTR(@"Audio stays on the Mac"),
          @"body": ASTR(@"Transcription does not use the cloud.")},
        @{@"title": ASTR(@"The cloud is your choice"),
          @"body": ASTR(@"Online recaps and transcription are off.")},
        @{@"title": ASTR(@"Notify participants"),
          @"body": ASTR(@"Recording requires the consent of others.")}
    ];

    for (NSInteger i = 0; i < 3; i++) {
        CGFloat x = startX + i * (cardWidth + gap);
        NSView* c = [self card:[self rect:x top:cardTop width:cardWidth height:cardHeight]
                         color:AscoltoTheme.card radius:14 border:YES];
        NSTextField* t = [AscoltoTheme label:cards[i][@"title"]
                                        font:[AscoltoTheme semiboldFontOfSize:15]
                                       color:AscoltoTheme.ink];
        t.frame = NSMakeRect(20, 20, cardWidth - 40, 22);
        [c addSubview:t];

        NSTextField* b = [AscoltoTheme label:cards[i][@"body"]
                                        font:[AscoltoTheme captionFont]
                                       color:AscoltoTheme.muted];
        b.maximumNumberOfLines = 2;
        b.frame = NSMakeRect(20, 46, cardWidth - 40, 44);
        [c addSubview:b];
    }

    /* Single Continue button */
    [self button:ASTR(@"Continue") style:AscoltoButtonStylePrimary
               x:(self.width - 240) / 2 top:620 width:240 height:44
          action:@selector(next:)];
}

- (void)renderPermissions {
    [self text:ASTR(@"Two permissions needed")
             x:140 top:74 width:self.width - 280 height:34
          font:[AscoltoTheme semiboldFontOfSize:26] color:AscoltoTheme.ink lines:1 align:NSTextAlignmentCenter];
    [self text:ASTR(@"The other two are optional: you can grant them later.")
             x:140 top:114 width:self.width - 280 height:22
          font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:1 align:NSTextAlignmentCenter];

    CGFloat cardWidth = 774;
    CGFloat cardHeight = 318;
    CGFloat cardX = (self.width - cardWidth) / 2;
    CGFloat cardTop = 165;
    NSView* card = [self card:[self rect:cardX top:cardTop width:cardWidth height:cardHeight]
                        color:AscoltoTheme.card radius:14 border:YES];

    NSArray* definitions = @[
        @{@"key": @"microphonePermission", @"name": ASTR(@"Microphone"),
          @"body": ASTR(@"Needed to transcribe your voice."),
          @"required": @YES, @"kind": @"mic"},
        @{@"key": @"audioCapturePermission", @"name": ASTR(@"System audio"),
          @"body": ASTR(@"Needed to hear the other participants."),
          @"required": @YES, @"kind": @"sys"},
        @{@"key": @"accessibilityPermission", @"name": ASTR(@"Accessibility"),
          @"body": ASTR(@"Reads the call window title."),
          @"required": @NO, @"kind": @"ax"},
        @{@"key": @"calendarPermission", @"name": ASTR(@"Calendar"),
          @"body": ASTR(@"Adds title and participants."),
          @"required": @NO, @"kind": @"calendar"}
    ];

    CGFloat rowH = cardHeight / 4.0;
    for (NSInteger i = 0; i < 4; i++) {
        CGFloat y = i * rowH;
        NSDictionary* def = definitions[i];
        NSString* key = def[@"key"];
        NSString* name = def[@"name"];
        NSString* body = def[@"body"];
        BOOL required = [def[@"required"] boolValue];
        NSString* kind = def[@"kind"];
        NSInteger state = [self state:key];
        BOOL granted = (state == 2);

        /* Divider */
        if (i > 0) {
            NSView* rule = [AscoltoTheme ruleView];
            rule.frame = NSMakeRect(0, y, cardWidth, 1);
            [card addSubview:rule];
        }

        /* Title */
        NSTextField* titleLabel = [AscoltoTheme label:name font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
        [titleLabel sizeToFit];
        titleLabel.frame = NSMakeRect(24, y + 17, NSWidth(titleLabel.frame), 22);
        [card addSubview:titleLabel];

        /* Pill badge: Necessario / Facoltativo */
        NSString* need = required ? ASTR(@"Necessary") : ASTR(@"Optional");
        NSTextField* needLabel = [NSTextField labelWithString:need];
        needLabel.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold];
        needLabel.textColor = AscoltoTheme.muted;
        [needLabel sizeToFit];
        CGFloat pillW = NSWidth(needLabel.frame) + 16;
        AscoltoFillView* pill = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(24 + NSWidth(titleLabel.frame) + 10, y + 18, pillW, 20)];
        pill.fillColor = AscoltoTheme.subtle;
        pill.cornerRadius = 7;
        pill.topLeftOrigin = YES;
        pill.accessibilityRole = NSAccessibilityStaticTextRole;
        pill.accessibilityLabel = need;
        needLabel.frame = NSMakeRect(8, 2, NSWidth(needLabel.frame), NSHeight(needLabel.frame));
        needLabel.backgroundColor = NSColor.clearColor;
        needLabel.drawsBackground = NO;
        [pill addSubview:needLabel];
        [card addSubview:pill];

        /* Body subtitle */
        NSTextField* bodyLabel = [AscoltoTheme label:body font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        bodyLabel.frame = NSMakeRect(24, y + 42, 450, 20);
        [card addSubview:bodyLabel];

        /* Right status icon and label - aligned in the same column across all rows */
        NSString* statusText = granted ? ASTR(@"Granted") : required ? ASTR(@"Missing") : ASTR(@"Inactive");
        AscoltoTone tone = granted ? AscoltoToneSuccess : required ? AscoltoToneRequired : AscoltoToneOptional;
        NSString* symbol = granted ? @"checkmark.circle.fill" : required ? @"xmark.circle.fill" : @"minus.circle.fill";

        NSImageView* statusIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 16, 16)];
        statusIcon.image = [AscoltoTheme symbolNamed:symbol pointSize:13 weight:NSFontWeightSemibold];
        statusIcon.contentTintColor = [AscoltoTheme toneInk:tone];
        statusIcon.accessibilityLabel = statusText;

        NSTextField* statusLabel = [NSTextField labelWithString:statusText];
        statusLabel.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        statusLabel.textColor = [AscoltoTheme toneInk:tone];
        [statusLabel sizeToFit];

        CGFloat statusX = cardWidth - 24 - 98 - 16 - 92;
        NSStackView* statusStack = [NSStackView stackViewWithViews:@[statusIcon, statusLabel]];
        statusStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        statusStack.alignment = NSLayoutAttributeCenterY;
        statusStack.spacing = 6;
        statusStack.frame = NSMakeRect(statusX, y + 27, 92, 24);
        statusStack.accessibilityRole = NSAccessibilityStaticTextRole;
        [card addSubview:statusStack];

        /* Allow button (only if not granted) */
        if (!granted) {
            AscoltoButton* allowBtn = [AscoltoButton title:ASTR(@"Allow")
                                                     style:required ? AscoltoButtonStylePrimary : AscoltoButtonStylePlain
                                                    target:self action:@selector(requestAccess:)];
            allowBtn.identifier = kind;
            allowBtn.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Allow"), name];
            allowBtn.frame = NSMakeRect(cardWidth - 24 - 98, y + 22, 98, 34);
            [card addSubview:allowBtn];
        }
    }

    /* Back button */
    AscoltoButton* backBtn = [self button:[NSString stringWithFormat:@"‹ %@", ASTR(@"Back")]
                                    style:AscoltoButtonStyleText
                                        x:80 top:626 width:100 height:32
                                   action:@selector(back:)];
    backBtn.accessibilityLabel = ASTR(@"Back");
    NSMutableParagraphStyle* leftStyle = [[NSMutableParagraphStyle alloc] init];
    leftStyle.alignment = NSTextAlignmentLeft;
    backBtn.attributedTitle = [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"‹ %@", ASTR(@"Back")]
        attributes:@{
            NSForegroundColorAttributeName: [AscoltoTheme toneInk:AscoltoToneSuccess],
            NSFontAttributeName: [AscoltoTheme mediumFontOfSize:14],
            NSParagraphStyleAttributeName: leftStyle
        }];

    /* Continue button (can continue without system audio) */
    [self button:ASTR(@"Continue") style:AscoltoButtonStylePrimary
               x:(self.width - 240) / 2 top:620 width:240 height:44
          action:@selector(next:)];

    /* Consequence note when system audio is not granted */
    if ([self state:@"audioCapturePermission"] != 2) {
        [self text:ASTR(@"Without system audio you only record your own microphone.")
                 x:140 top:680 width:self.width - 280 height:20
              font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:1 align:NSTextAlignmentCenter];
    }
}

- (void)renderLiveTranslation {
    [self text:ASTR(@"Do you want translation during calls?")
             x:140 top:126 width:self.width - 280 height:34
          font:[AscoltoTheme semiboldFontOfSize:26] color:AscoltoTheme.ink lines:1 align:NSTextAlignmentCenter];
    [self text:ASTR(@"If your calls are in English, see Italian sentence by sentence.")
             x:140 top:170 width:self.width - 280 height:24
          font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:1 align:NSTextAlignmentCenter];

    CGFloat cardWidth = 598;
    CGFloat cardHeight = 86;
    CGFloat cardX = (self.width - cardWidth) / 2;
    CGFloat cardTop = 231;
    NSView* card = [self card:[self rect:cardX top:cardTop width:cardWidth height:cardHeight]
                        color:AscoltoTheme.card radius:14 border:YES];

    NSTextField* titleLabel = [AscoltoTheme label:ASTR(@"Live translation") font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    titleLabel.frame = NSMakeRect(24, 20, 450, 22);
    [card addSubview:titleLabel];

    NSTextField* subLabel = [AscoltoTheme label:ASTR(@"On your Mac: no text goes to the cloud") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    subLabel.frame = NSMakeRect(24, 44, 450, 20);
    [card addSubview:subLabel];

    self.liveToggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(cardWidth - 24 - 46, 30, 46, 26)];
    self.liveToggle.state = [self.snapshot()[@"liveEnabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    self.liveToggle.target = self;
    self.liveToggle.action = @selector(toggleLive:);
    self.liveToggle.accessibilityLabel = ASTR(@"Live translation");
    [card addSubview:self.liveToggle];

    [self text:ASTR(@"You can change it anytime in Settings or from the menu bar.")
             x:140 top:360 width:self.width - 280 height:22
          font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:1 align:NSTextAlignmentCenter];

    /* Back button */
    AscoltoButton* backBtn = [self button:[NSString stringWithFormat:@"‹ %@", ASTR(@"Back")]
                                    style:AscoltoButtonStyleText
                                        x:80 top:626 width:100 height:32
                                   action:@selector(back:)];
    backBtn.accessibilityLabel = ASTR(@"Back");
    NSMutableParagraphStyle* leftStyle = [[NSMutableParagraphStyle alloc] init];
    leftStyle.alignment = NSTextAlignmentLeft;
    backBtn.attributedTitle = [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"‹ %@", ASTR(@"Back")]
        attributes:@{
            NSForegroundColorAttributeName: [AscoltoTheme toneInk:AscoltoToneSuccess],
            NSFontAttributeName: [AscoltoTheme mediumFontOfSize:14],
            NSParagraphStyleAttributeName: leftStyle
        }];

    /* Start button */
    [self button:ASTR(@"Start") style:AscoltoButtonStylePrimary
               x:(self.width - 240) / 2 top:620 width:240 height:44
          action:@selector(finish:)];
}

- (void)next:(id)sender {
    (void)sender;
    if (self.step >= 2) {
        [self finish:sender];
        return;
    }
    self.step++;
    [self render];
}

- (void)back:(id)sender {
    (void)sender;
    self.step = MAX(0, self.step - 1);
    [self render];
}

- (void)finish:(id)sender {
    (void)sender;
    if (self.finish) self.finish();
    [self close];
}

- (void)requestAccess:(AscoltoButton*)sender {
    if (self.requestPermission) self.requestPermission(sender.identifier);
}

- (void)toggleLive:(NSSwitch*)sender {
    if (self.setLiveTranslation) self.setLiveTranslation(sender.state == NSControlStateValueOn);
}

@end
