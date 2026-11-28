#import "onboarding.h"
#import "theme.h"
#import "strings.h"

@interface AscoltoOnboardingCanvas : NSView
@end
@implementation AscoltoOnboardingCanvas
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [AscoltoTheme.surface setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
}
@end


@interface AscoltoOnboardingController ()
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
    NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 653)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (!self) return nil;
    window.title = @"Ascolto";
    window.titleVisibility = NSWindowTitleHidden;
    window.titlebarAppearsTransparent = YES;
    window.styleMask |= NSWindowStyleMaskFullSizeContentView;
    window.backgroundColor = AscoltoTheme.surface;
    window.releasedWhenClosed = NO;
    window.movableByWindowBackground = YES;
    _canvas = [[AscoltoOnboardingCanvas alloc] initWithFrame:window.contentView.bounds];
    _canvas.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    window.contentView = _canvas;
    [self render];
    return self;
}

- (void)present {
    self.step = 0;
    const char* preview = getenv("ASCOLTO_ONBOARDING_STEP");
    if (preview && *preview) self.step = MAX(0, MIN(4, atoi(preview)));
    [self render];
    [self.window center];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [self.window makeKeyAndOrderFront:nil];
    self.signature = [self permissionSignature];
    __weak AscoltoOnboardingController* weakSelf = self;
    [self.timer invalidate];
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

- (NSString*)permissionSignature {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    return [NSString stringWithFormat:@"%@/%@/%@/%@", values[@"microphonePermission"], values[@"audioCapturePermission"], values[@"accessibilityPermission"], values[@"calendarPermission"]];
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
                font:(NSFont*)font color:(NSColor*)color lines:(NSInteger)lines {
    NSTextField* label = [AscoltoTheme label:text font:font color:color];
    label.frame = [self rect:x top:top width:w height:h];
    label.maximumNumberOfLines = lines;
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
    view.borderWidth = 0;
    (void)border;
    [self.canvas addSubview:view];
    return view;
}

- (void)pill:(NSString*)text x:(CGFloat)x top:(CGFloat)top width:(CGFloat)w tone:(AscoltoTone)tone {
    AscoltoStatusPill* pill = [AscoltoTheme statusPill:text tone:tone];
    pill.translatesAutoresizingMaskIntoConstraints = YES;
    pill.frame = [self rect:x top:top width:w height:26];
    [self.canvas addSubview:pill];
}

- (void)badge:(NSInteger)state x:(CGFloat)x top:(CGFloat)top {
    AscoltoTone tone = state == 2 ? AscoltoToneSuccess : state == 1 ? AscoltoToneRequired : AscoltoToneOptional;
    NSString* symbol = state == 2 ? @"checkmark" : state == 1 ? @"exclamationmark" : state == 3 ? @"minus" : @"exclamationmark";
    NSView* badge = [AscoltoTheme statusBadge:tone symbol:symbol];
    badge.frame = [self rect:x top:top width:26 height:26];
    [self.canvas addSubview:badge];
}

- (void)progress {
    CGFloat gap = 10, dash = 16;
    CGFloat total = 5 * dash + 4 * gap;
    CGFloat start = (self.width - total) / 2;
    AscoltoFillView* bar = [[AscoltoFillView alloc] initWithFrame:[self rect:start top:52 width:total height:4]];
    bar.topLeftOrigin = YES;
    bar.fillColor = NSColor.clearColor;
    [self.canvas addSubview:bar];
    for (NSInteger index = 0; index < 5; index++) {
        AscoltoFillView* dashView = [[AscoltoFillView alloc] initWithFrame:NSMakeRect((CGFloat)index * (dash + gap), 0, dash, 4)];
        dashView.topLeftOrigin = YES;
        dashView.cornerRadius = 2;
        dashView.fillColor = index <= self.step ? AscoltoTheme.primaryButton : AscoltoTheme.rule;
        [bar addSubview:dashView];
    }
    if (self.step == 0) {
        NSString* language = [AscoltoUILanguage() isEqual:@"it"] ? ASTR(@"Italian") : ASTR(@"English");
        AscoltoButton* toggle = [self button:language style:AscoltoButtonStyleText x:24 top:40 width:120 height:28 action:@selector(toggleLanguage:)];
        toggle.attributedTitle = [[NSAttributedString alloc] initWithString:language attributes:@{NSForegroundColorAttributeName: AscoltoTheme.muted, NSFontAttributeName: [AscoltoTheme mediumFontOfSize:11]}];
    }
}

- (void)render {
    for (NSView* view in self.canvas.subviews.copy) [view removeFromSuperview];
    CGFloat width = self.step == 0 ? 960 : self.step == 3 ? 640 : 1080;
    CGFloat height = self.step == 0 ? 653 : self.step == 3 ? 600 : 640;
    [self resizeToWidth:width height:height];
    [self progress];
    switch (self.step) {
        case 0: [self renderWelcome]; break;
        case 1: [self renderPermissions]; break;
        case 2: [self renderListening]; break;
        case 3: [self renderRecaps]; break;
        default: [self renderReady]; break;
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
    NSView* illustration = [self card:[self rect:84 top:120 width:self.width - 168 height:150] color:AscoltoTheme.subtle radius:14 border:NO];
    NSImage* icon = [NSImage imageNamed:NSImageNameApplicationIcon];
    NSImageView* image = [[NSImageView alloc] initWithFrame:NSMakeRect((illustration.bounds.size.width - 128) / 2, 11, 128, 128)];
    image.image = icon;
    image.imageScaling = NSImageScaleProportionallyUpOrDown;
    [illustration addSubview:image];

    NSTextField* eyebrow = [self text:ASTR(@"Welcome").uppercaseString x:84 top:298 width:self.width - 168 height:18 font:[AscoltoTheme microFont] color:[AscoltoTheme toneInk:AscoltoToneSuccess] lines:1];
    eyebrow.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    [self text:ASTR(@"Ascolto listens to your calls.\nIt does not send them anywhere.") x:84 top:322 width:self.width - 168 height:86
           font:[NSFont systemFontOfSize:30 weight:NSFontWeightSemibold] color:AscoltoTheme.ink lines:2];
    [self text:ASTR(@"It transcribes on the Mac, separates your voice from the others and, if you want, translates what you hear into Italian.")
            x:170 top:426 width:620 height:56 font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:3];

    NSView* privacy = [self card:[self rect:130 top:506 width:700 height:64] color:[AscoltoTheme toneFill:AscoltoToneSuccess] radius:12 border:NO];
    NSImage* check = [AscoltoTheme symbolNamed:@"checkmark.shield.fill" pointSize:18 weight:NSFontWeightSemibold];
    NSImageView* checkView = [[NSImageView alloc] initWithFrame:NSMakeRect(18, 20, 24, 24)];
    checkView.image = check;
    checkView.contentTintColor = [AscoltoTheme toneInk:AscoltoToneSuccess];
    [privacy addSubview:checkView];
    NSTextField* copy = [AscoltoTheme label:ASTR(@"Audio stays on the Mac. If you enable AI recaps, only the transcript text is sent to the provider you choose.")
                                      font:[AscoltoTheme captionFont] color:[AscoltoTheme toneInk:AscoltoToneSuccess]];
    copy.maximumNumberOfLines = 2;
    copy.frame = NSMakeRect(54, 20, 626, 34);
    [privacy addSubview:copy];

    [self button:ASTR(@"Start") style:AscoltoButtonStylePrimary x:300 top:590 width:210 height:44 action:@selector(next:)];
    [self button:ASTR(@"I will do it later") style:AscoltoButtonStylePlain x:526 top:590 width:210 height:44 action:@selector(skip:)];
}

- (void)renderPermissions {
    [self text:ASTR(@"Give Ascolto what it needs") x:48 top:74 width:700 height:34 font:[AscoltoTheme semiboldFontOfSize:24] color:AscoltoTheme.ink lines:1];
    [self text:ASTR(@"You can change everything later in settings.") x:48 top:112 width:800 height:20 font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:1];
    [self text:ASTR(@"REQUIRED") x:48 top:154 width:400 height:16 font:[AscoltoTheme microFont] color:AscoltoTheme.muted lines:1];
    [self permissionRow:ASTR(@"Microphone") body:ASTR(@"To transcribe your voice.") top:182 state:[self state:@"microphonePermission"] kind:@"mic"];
    [self permissionRow:ASTR(@"System audio") body:ASTR(@"To hear the other participants and translate them. Requires “Screen & System Audio Recording”.") top:268 state:[self state:@"audioCapturePermission"] kind:@"sys"];
    [self text:ASTR(@"OPTIONAL") x:48 top:364 width:400 height:16 font:[AscoltoTheme microFont] color:AscoltoTheme.muted lines:1];
    [self permissionRow:ASTR(@"Accessibility") body:ASTR(@"To recognise the call window.") top:392 state:[self state:@"accessibilityPermission"] kind:@"ax"];
    [self permissionRow:ASTR(@"Calendar") body:ASTR(@"To add title and participants to the transcript.") top:478 state:[self state:@"calendarPermission"] kind:@"calendar"];

    [self separatorAt:574 width:self.width - 96];
    [self button:ASTR(@"Back") style:AscoltoButtonStyleText x:48 top:588 width:100 height:30 action:@selector(back:)];
    if ([self state:@"audioCapturePermission"] != 2)
        [self text:ASTR(@"Without system audio you will only hear your own voice.") x:160 top:590 width:470 height:26 font:[AscoltoTheme mediumFontOfSize:12] color:[AscoltoTheme toneInk:AscoltoToneOptional] lines:1];
    [self button:ASTR(@"Skip optional") style:AscoltoButtonStyleText x:660 top:588 width:160 height:30 action:@selector(skipOptional:)];
    [self button:ASTR(@"Continue") style:AscoltoButtonStylePrimary x:self.width - 256 top:588 width:160 height:36 action:@selector(next:)];
}

- (void)permissionRow:(NSString*)name body:(NSString*)body top:(CGFloat)top state:(NSInteger)state kind:(NSString*)kind {
    NSView* row = [self card:[self rect:48 top:top width:self.width - 96 height:76] color:AscoltoTheme.card radius:10 border:YES];
    AscoltoTone tone = state == 2 ? AscoltoToneSuccess : state == 1 ? AscoltoToneRequired : AscoltoToneOptional;
    NSString* symbol = state == 2 ? @"checkmark" : state == 1 ? @"exclamationmark" : @"exclamationmark";
    NSView* badge = [AscoltoTheme statusBadge:tone symbol:symbol];
    badge.frame = NSMakeRect(18, 24, 26, 26);
    [row addSubview:badge];
    NSTextField* title = [AscoltoTheme label:name font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    title.frame = NSMakeRect(60, 16, 600, 22);
    [row addSubview:title];
    NSTextField* subtitle = [AscoltoTheme label:body font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    subtitle.maximumNumberOfLines = 2;
    subtitle.frame = NSMakeRect(60, 38, 640, 30);
    [row addSubview:subtitle];
    CGFloat rowWidth = self.width - 96;
    NSString* stateText = state == 2 ? ASTR(@"Granted") : state == 1 ? ASTR(@"Not granted") : state == 3 ? ASTR(@"Restricted") : ASTR(@"Not active");
    AscoltoStatusPill* pill = [AscoltoTheme statusPill:stateText tone:tone];
    pill.translatesAutoresizingMaskIntoConstraints = YES;
    pill.frame = NSMakeRect(rowWidth - 216, 25, 96, 26);
    [row addSubview:pill];
    if (state != 2) {
        AscoltoButton* action = [AscoltoButton title:state == 1 ? ASTR(@"Open settings") : ASTR(@"Allow") style:AscoltoButtonStylePlain target:self action:@selector(requestAccess:)];
        action.identifier = kind;
        action.frame = NSMakeRect(rowWidth - 112, 22, 100, 32);
        [row addSubview:action];
    }
}

- (void)separatorAt:(CGFloat)top width:(CGFloat)width {
    NSView* rule = [AscoltoTheme ruleView];
    rule.frame = [self rect:48 top:top width:width height:1];
    [self.canvas addSubview:rule];
}

- (void)renderListening {
    [self text:ASTR(@"Choose how to listen") x:48 top:74 width:700 height:34 font:[AscoltoTheme semiboldFontOfSize:24] color:AscoltoTheme.ink lines:1];
    [self text:ASTR(@"Transcription stays on the Mac. Live translation is optional.") x:48 top:112 width:800 height:20 font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:1];

    NSView* whisper = [self card:[self rect:48 top:156 width:self.width - 96 height:76] color:AscoltoTheme.card radius:10 border:YES];
    NSView* badge = [AscoltoTheme statusBadge:AscoltoToneSuccess symbol:@"checkmark"];
    badge.frame = NSMakeRect(18, 24, 26, 26);
    [whisper addSubview:badge];
    NSTextField* title = [AscoltoTheme label:ASTR(@"On-device transcription") font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    title.frame = NSMakeRect(60, 16, 600, 22);
    [whisper addSubview:title];
    NSTextField* body = [AscoltoTheme label:ASTR(@"Whistle · included, already selected. Change the model in settings.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    body.maximumNumberOfLines = 2;
    body.frame = NSMakeRect(60, 38, 700, 30);
    [whisper addSubview:body];
    AscoltoStatusPill* included = [AscoltoTheme statusPill:ASTR(@"Included") tone:AscoltoToneSuccess];
    included.translatesAutoresizingMaskIntoConstraints = YES;
    included.frame = NSMakeRect(self.width - 96 - 116, 25, 96, 26);
    [whisper addSubview:included];

    [self text:ASTR(@"Live translation") x:48 top:260 width:400 height:24 font:[AscoltoTheme semiboldFontOfSize:17] color:AscoltoTheme.ink lines:1];
    [self text:ASTR(@"Translate what the others say into Italian while you talk.") x:48 top:288 width:760 height:20 font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted lines:1];
    self.liveToggle = [[NSSwitch alloc] initWithFrame:[self rect:self.width - 96 top:262 width:46 height:26]];
    self.liveToggle.state = [self.snapshot()[@"liveEnabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    self.liveToggle.target = self;
    self.liveToggle.action = @selector(toggleLive:);
    [self.canvas addSubview:self.liveToggle];

    NSView* languages = [self card:[self rect:48 top:326 width:self.width - 96 height:154] color:AscoltoTheme.subtle radius:12 border:NO];
    [self labelIn:languages text:ASTR(@"FROM") x:22 top:18 width:120 height:16 font:[AscoltoTheme microFont] color:AscoltoTheme.muted];
    [self labelIn:languages text:ASTR(@"Detected automatically") x:22 top:40 width:380 height:24 font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
    [self labelIn:languages text:ASTR(@"You can force a language from the live panel.") x:22 top:66 width:440 height:20 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    [self labelIn:languages text:ASTR(@"TO") x:452 top:18 width:120 height:16 font:[AscoltoTheme microFont] color:AscoltoTheme.muted];
    [self labelIn:languages text:ASTR(@"Italian") x:452 top:40 width:260 height:24 font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
    [self labelIn:languages text:@"Apple Translation · on-device" x:452 top:66 width:300 height:20 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    NSString* pair = @"English → Italian";
    AscoltoStatusPill* pairPill = [AscoltoTheme statusPill:ASTR(pair) tone:AscoltoToneSuccess];
    pairPill.translatesAutoresizingMaskIntoConstraints = YES;
    pairPill.frame = NSMakeRect(self.width - 96 - 178, 34, 150, 26);
    [languages addSubview:pairPill];
    NSTextField* missing = [AscoltoTheme label:ASTR(@"If a language is missing we show a warning and the original: no downloads during the call.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    missing.maximumNumberOfLines = 2;
    missing.frame = NSMakeRect(22, 112, self.width - 96 - 44, 34);
    [languages addSubview:missing];

    NSView* privacy = [self card:[self rect:48 top:506 width:self.width - 96 height:48] color:[AscoltoTheme toneFill:AscoltoToneSuccess] radius:12 border:NO];
    [self labelIn:privacy text:ASTR(@"Only sentence text is translated. Audio never leaves the Mac.") x:18 top:15 width:self.width - 96 - 36 height:20 font:[AscoltoTheme mediumFontOfSize:12] color:[AscoltoTheme toneInk:AscoltoToneSuccess]];

    [self button:ASTR(@"Back") style:AscoltoButtonStyleText x:48 top:588 width:100 height:30 action:@selector(back:)];
    [self button:ASTR(@"Continue") style:AscoltoButtonStylePrimary x:self.width - 256 top:588 width:160 height:36 action:@selector(next:)];
}

- (NSTextField*)labelIn:(NSView*)container text:(NSString*)text x:(CGFloat)x top:(CGFloat)top width:(CGFloat)w height:(CGFloat)h font:(NSFont*)font color:(NSColor*)color {
    NSTextField* label = [AscoltoTheme label:text font:font color:color];
    label.frame = NSMakeRect(x, top, w, h);
    label.maximumNumberOfLines = h > 26 ? 2 : 1;
    [container addSubview:label];
    return label;
}

- (void)renderRecaps {
    [self text:ASTR(@"Do you want call recaps?") x:32 top:78 width:556 height:32 font:[AscoltoTheme semiboldFontOfSize:23] color:AscoltoTheme.ink lines:1];
    [self text:ASTR(@"After each call Ascolto can prepare decisions, actions and open points.") x:32 top:114 width:556 height:34 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:2];
    [self text:ASTR(@"OPTIONAL STEP") x:32 top:154 width:200 height:16 font:[AscoltoTheme microFont] color:[AscoltoTheme toneInk:AscoltoToneSuccess] lines:1];

    AscoltoButton* chatgpt = [AscoltoButton title:@"" style:AscoltoButtonStylePrimary target:self action:@selector(openProviders:)];
    chatgpt.frame = [self rect:32 top:184 width:556 height:78];
    chatgpt.attributedTitle = [[NSAttributedString alloc] initWithString:@"" attributes:@{}];
    [self.canvas addSubview:chatgpt];
    chatgpt.title = @"";
    [self labelIn:chatgpt text:@"◎" x:20 top:16 width:34 height:30 font:[NSFont systemFontOfSize:22 weight:NSFontWeightBold] color:NSColor.whiteColor];
    [self labelIn:chatgpt text:ASTR(@"Sign in with ChatGPT") x:64 top:14 width:440 height:24 font:[AscoltoTheme semiboldFontOfSize:15] color:NSColor.whiteColor];
    [self labelIn:chatgpt text:ASTR(@"Use your ChatGPT plan for recaps.") x:64 top:38 width:440 height:20 font:[AscoltoTheme captionFont] color:NSColor.whiteColor];
    [self labelIn:chatgpt text:@"→" x:500 top:24 width:36 height:26 font:[NSFont systemFontOfSize:18 weight:NSFontWeightBold] color:NSColor.whiteColor];

    AscoltoButton* openrouter = [AscoltoButton title:@"" style:AscoltoButtonStylePlain target:self action:@selector(openProviders:)];
    openrouter.frame = [self rect:32 top:276 width:556 height:78];
    [self.canvas addSubview:openrouter];
    [self labelIn:openrouter text:@"⌘" x:20 top:16 width:34 height:30 font:[NSFont systemFontOfSize:20 weight:NSFontWeightBold] color:AscoltoTheme.ink];
    [self labelIn:openrouter text:ASTR(@"Use OpenRouter") x:64 top:14 width:440 height:24 font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    [self labelIn:openrouter text:ASTR(@"Have an API key? Connect your account.") x:64 top:38 width:440 height:20 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    [self labelIn:openrouter text:@"→" x:500 top:24 width:36 height:26 font:[NSFont systemFontOfSize:18 weight:NSFontWeightBold] color:AscoltoTheme.muted];

    [self text:ASTR(@"Other providers") x:32 top:372 width:200 height:18 font:[AscoltoTheme mediumFontOfSize:12] color:[AscoltoTheme toneInk:AscoltoToneSuccess] lines:1];
    [self text:ASTR(@"OpenCode and the other providers live in settings.") x:32 top:398 width:520 height:34 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:2];

    [self button:ASTR(@"Back") style:AscoltoButtonStyleText x:32 top:524 width:100 height:36 action:@selector(back:)];
    [self button:ASTR(@"Configure later") style:AscoltoButtonStylePlain x:250 top:524 width:170 height:36 action:@selector(next:)];
    [self button:ASTR(@"Continue") style:AscoltoButtonStylePrimary x:430 top:524 width:178 height:36 action:@selector(next:)];
}

- (void)renderReady {
    [self text:ASTR(@"All set") x:48 top:74 width:700 height:36 font:[AscoltoTheme semiboldFontOfSize:26] color:AscoltoTheme.ink lines:1];
    [self text:ASTR(@"Ascolto starts by itself when it detects a call. You can always start it by hand from the menu bar.") x:48 top:114 width:900 height:34 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:2];
    NSArray* names = @[ASTR(@"Microphone"), ASTR(@"System audio"), ASTR(@"Live translation"), ASTR(@"AI recaps")];
    NSString* live = [self.snapshot()[@"liveEnabled"] boolValue] ? @"Attiva · EN → IT" : ASTR(@"Not active");
    NSArray* states = @[[self state:@"microphonePermission"] == 2 ? ASTR(@"Granted") : ASTR(@"Not granted"),
                        [self state:@"audioCapturePermission"] == 2 ? ASTR(@"Granted") : ASTR(@"Not granted"),
                        live, @""];
    NSString* ai = self.snapshot()[@"aiLabel"];
    NSMutableArray* detail = [states mutableCopy];
    detail[3] = ai.length ? ai : ASTR(@"Not configured");
    NSArray* badgeStates = @[@([self state:@"microphonePermission"] == 2 ? 2 : 1),
                             @([self state:@"audioCapturePermission"] == 2 ? 2 : 1),
                             @(2), @(ai.length ? 2 : 0)];
    for (NSInteger index = 0; index < 4; index++) {
        CGFloat top = 166 + index * 46;
        [self badge:[badgeStates[index] integerValue] x:48 top:top];
        [self text:names[index] x:90 top:top + 1 width:320 height:24 font:[AscoltoTheme mediumFontOfSize:14] color:AscoltoTheme.ink lines:1];
        [self text:detail[index] x:420 top:top + 3 width:300 height:20 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:1];
        [self separatorAt:top + 32 width:self.width - 96];
    }
    [self text:@"Documenti/Ascolto" x:48 top:498 width:600 height:20 font:[AscoltoTheme mediumFontOfSize:12] color:AscoltoTheme.ink lines:1];
    [self text:ASTR(@"You can change the folder in settings.") x:48 top:518 width:600 height:20 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:1];
    [self separatorAt:556 width:self.width - 96];
    [self text:ASTR(@"No recording starts without a call or a manual start.") x:48 top:596 width:480 height:20 font:[AscoltoTheme captionFont] color:AscoltoTheme.muted lines:1];
    [self button:ASTR(@"Start listening") style:AscoltoButtonStylePrimary x:self.width - 520 top:584 width:220 height:40 action:@selector(finish:)];
    [self button:ASTR(@"Open the menu bar") style:AscoltoButtonStylePlain x:self.width - 280 top:584 width:160 height:40 action:@selector(finish:)];
}

- (void)next:(id)sender {
    (void)sender;
    if (self.step >= 4) { [self finish:sender]; return; }
    self.step++;
    [self render];
}

- (void)back:(id)sender {
    (void)sender;
    self.step = MAX(0, self.step - 1);
    [self render];
}

- (void)skipOptional:(id)sender {
    (void)sender;
    self.step = 2;
    [self render];
}

- (void)skip:(id)sender {
    (void)sender;
    if (self.finish) self.finish();
    [self close];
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

- (void)toggleLanguage:(id)sender {
    (void)sender;
    NSString* next = [AscoltoUILanguage() isEqual:@"it"] ? @"en" : @"it";
    AscoltoSetUILanguagePreference(next);
    [NSUserDefaults.standardUserDefaults setObject:next forKey:@"uiLanguage"];
    [self render];
}

- (void)openProviders:(id)sender {
    (void)sender;
    if (self.openSettings) self.openSettings(@"AI providers");
    [self close];
}

@end
