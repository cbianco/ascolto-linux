#import "theme.h"

static NSColor* tone(NSInteger light, NSInteger dark) {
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

@implementation AscoltoFillView
- (BOOL)isFlipped { return self.topLeftOrigin; }
- (void)setFillColor:(NSColor*)color { _fillColor = color; [self setNeedsDisplay:YES]; }
- (void)setBorderColor:(NSColor*)color { _borderColor = color; [self setNeedsDisplay:YES]; }
- (void)setCornerRadius:(CGFloat)radius { _cornerRadius = radius; [self setNeedsDisplay:YES]; }
- (void)setBorderWidth:(CGFloat)width { _borderWidth = width; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:self.cornerRadius yRadius:self.cornerRadius];
    [(self.fillColor ?: [NSColor clearColor]) setFill];
    [path fill];
    if (self.borderColor && self.borderWidth > 0) {
        [self.borderColor setStroke];
        path.lineWidth = self.borderWidth;
        [path stroke];
    }
}
@end

@implementation AscoltoStatusPill
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.cornerRadius = 13;
    self.borderWidth = 0;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    _label = [NSTextField labelWithString:@""];
    _label.alignment = NSTextAlignmentCenter;
    _label.translatesAutoresizingMaskIntoConstraints = NO;
    _label.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    [self addSubview:_label];
    [NSLayoutConstraint activateConstraints:@[
        [_label.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [_label.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
        [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.heightAnchor constraintEqualToConstant:26],
    ]];
    return self;
}
- (void)setText:(NSString*)text tone:(AscoltoTone)tone {
    self.label.stringValue = text ?: @"";
    self.label.textColor = [AscoltoTheme toneInk:tone];
    self.fillColor = [AscoltoTheme toneFill:tone];
    self.cornerRadius = 13;
}
@end

/* Appearance-aware card: fills with the card token and draws the 1 px rule. */
@interface AscoltoCardView : NSView
@end

@implementation AscoltoCardView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:14 yRadius:14];
    [[AscoltoTheme card] setFill];
    [path fill];
}
@end

@interface AscoltoBadgeView : AscoltoFillView
@property (nonatomic, assign) AscoltoTone tone;
@property (nonatomic, strong) NSImage* symbol;
@property (nonatomic, strong) NSImageView* symbolView;
@end

@implementation AscoltoBadgeView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    self.cornerRadius = 8.0;
    self.borderWidth = 0;
    self.topLeftOrigin = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    NSImageView* image = [[NSImageView alloc] initWithFrame:NSZeroRect];
    image.translatesAutoresizingMaskIntoConstraints = NO;
    image.imageScaling = NSImageScaleProportionallyDown;
    image.contentTintColor = AscoltoTheme.muted;
    [self addSubview:image];
    [NSLayoutConstraint activateConstraints:@[
        [image.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [image.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [image.widthAnchor constraintEqualToConstant:15],
        [image.heightAnchor constraintEqualToConstant:15],
    ]];
    self.symbolView = image;
    [self.widthAnchor constraintEqualToConstant:26].active = YES;
    [self.heightAnchor constraintEqualToConstant:26].active = YES;
    return self;
}
- (void)setTone:(AscoltoTone)tone {
    _tone = tone;
    self.fillColor = [AscoltoTheme toneFill:tone];
    self.symbolView.contentTintColor = [AscoltoTheme toneInk:tone];
}
- (void)setSymbol:(NSImage*)symbol {
    _symbol = symbol;
    self.symbolView.image = [symbol imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:[AscoltoTheme toneInk:self.tone]]];
}
@end

@implementation AscoltoButton
+ (instancetype)title:(NSString*)title style:(AscoltoButtonStyle)style target:(id)target action:(SEL)action {
    AscoltoButton* button = [AscoltoButton buttonWithTitle:title target:target action:action];
    button.style = style;
    button.bordered = NO;
    button.wantsLayer = YES;
    button.layer.cornerRadius = 10;
    button.focusRingType = NSFocusRingTypeNone;
    [button applyStyle];
    return button;
}
- (void)applyStyle {
    BOOL isDark = [self.effectiveAppearance.name containsString:@"Dark"];
    NSColor* destructiveFill = isDark ? [NSColor colorWithRed:0.35 green:0.12 blue:0.12 alpha:1.0] : [NSColor colorWithRed:0.98 green:0.89 blue:0.89 alpha:1.0];
    NSColor* destructiveInk = isDark ? [NSColor colorWithRed:1.0 green:0.55 blue:0.55 alpha:1.0] : [NSColor colorWithRed:0.75 green:0.15 blue:0.15 alpha:1.0];
    NSColor* ink = self.style == AscoltoButtonStylePrimary ? NSColor.whiteColor
                 : self.style == AscoltoButtonStyleDestructive ? destructiveInk
                 : self.style == AscoltoButtonStyleText ? AscoltoTheme.primary
                 : AscoltoTheme.ink;
    NSFont* font = [NSFont systemFontOfSize:13 weight:self.style == AscoltoButtonStylePrimary ? NSFontWeightSemibold : NSFontWeightMedium];
    NSMutableParagraphStyle* centred = [[NSMutableParagraphStyle alloc] init];
    centred.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title attributes:@{NSForegroundColorAttributeName: ink, NSFontAttributeName: font, NSParagraphStyleAttributeName: centred}];
    NSColor* fill = self.style == AscoltoButtonStylePrimary ? AscoltoTheme.primaryButton
                   : self.style == AscoltoButtonStylePlain ? AscoltoTheme.controlFill
                   : self.style == AscoltoButtonStyleDestructive ? destructiveFill
                   : NSColor.clearColor;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = fill.CGColor;
        self.layer.borderWidth = self.style == AscoltoButtonStylePlain ? 1 : 0;
        self.layer.borderColor = AscoltoTheme.rule.CGColor;
    }];
}
- (void)setTitle:(NSString*)title { [super setTitle:title]; [self applyStyle]; }
- (void)setEnabled:(BOOL)enabled { [super setEnabled:enabled]; self.alphaValue = enabled ? 1 : 0.5; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self applyStyle]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self applyStyle]; }
@end

@interface AscoltoRuleView : NSView
@end

@implementation AscoltoRuleView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[AscoltoTheme rule] setFill];
    NSRectFill(self.bounds);
}
@end

@implementation AscoltoTheme

+ (NSColor*)canvas { return tone(0xE8EBE4, 0x101A16); }
+ (NSColor*)surface { return tone(0xFCFDFB, 0x12211B); }
+ (NSColor*)screen { return tone(0xF7F8F3, 0x12211B); }
+ (NSColor*)field { return tone(0xECEDE5, 0x22342B); }
+ (NSColor*)card { return tone(0xFFFFFF, 0x1A2B23); }
+ (NSColor*)subtle { return tone(0xF1F2ED, 0x22342B); }
+ (NSColor*)rule { return tone(0xDDE4DC, 0x31463B); }
+ (NSColor*)ink { return tone(0x1C3029, 0xF4F6EF); }
+ (NSColor*)muted { return tone(0x64766D, 0xA7B5AA); }
+ (NSColor*)primary { return tone(0x17372F, 0x9FD5BC); }
+ (NSColor*)primaryButton { return tone(0x17372F, 0x2F6B4F); }
+ (NSColor*)controlFill { return tone(0xFFFFFF, 0x2A3D33); }
+ (NSColor*)accent { return tone(0x2F6B4F, 0x63D29A); }

+ (NSColor*)toneFill:(AscoltoTone)toneKind {
    switch (toneKind) {
        case AscoltoToneSuccess: return tone(0xE7F3EA, 0x1B3327);
        case AscoltoToneRequired: return tone(0xFCE8E6, 0x3A1F1D);
        case AscoltoToneOptional: return tone(0xFFF1D6, 0x3A2E14);
        default: return tone(0xF1F2ED, 0x26332C);
    }
}

+ (NSColor*)toneInk:(AscoltoTone)toneKind {
    switch (toneKind) {
        case AscoltoToneSuccess: return tone(0x2E7D4F, 0x7FD3A2);
        case AscoltoToneRequired: return tone(0xB3261E, 0xF0877F);
        case AscoltoToneOptional: return tone(0xB26A00, 0xE9AE58);
        default: return tone(0x64766D, 0xA7B5AA);
    }
}

+ (NSColor*)toneBorder:(AscoltoTone)toneKind {
    switch (toneKind) {
        case AscoltoToneSuccess: return tone(0xBFDCC8, 0x2F5F42);
        case AscoltoToneRequired: return tone(0xEFC3BF, 0x6A3B36);
        case AscoltoToneOptional: return tone(0xEBD6A8, 0x6A5528);
        default: return tone(0xDDE4DC, 0x3B4C42);
    }
}

+ (NSColor*)speakerFill:(NSInteger)index {
    static const NSInteger light[] = {0xE7F3EA, 0xE8EAF6, 0xFFF1D6, 0xFBE4EF};
    static const NSInteger dark[] = {0x1B3327, 0x23253C, 0x3A2E14, 0x3A1F2A};
    NSInteger slot = ((index % 4) + 4) % 4;
    return tone(light[slot], dark[slot]);
}

+ (NSColor*)speakerInk:(NSInteger)index {
    static const NSInteger light[] = {0x2E7D4F, 0x4A55A2, 0x8A5200, 0xB35C86};
    static const NSInteger dark[] = {0x7FD3A2, 0x9AA4E0, 0xE9AE58, 0xE39BBB};
    NSInteger slot = ((index % 4) + 4) % 4;
    return tone(light[slot], dark[slot]);
}

+ (NSColor*)speakerSegment:(NSInteger)index {
    static const NSInteger light[] = {0x88B599, 0x989FC7, 0xBB9D6E, 0xC58AA4};
    static const NSInteger dark[] = {0x7FD3A2, 0x9AA4E0, 0xE9AE58, 0xE39BBB};
    NSInteger slot = ((index % 4) + 4) % 4;
    return tone(light[slot], dark[slot]);
}

+ (NSColor*)highlight { return tone(0xEDF1EA, 0x1F3329); }

+ (NSFont*)displayFont { return [NSFont systemFontOfSize:32 weight:NSFontWeightSemibold]; }
+ (NSFont*)titleFont { return [NSFont systemFontOfSize:22 weight:NSFontWeightSemibold]; }
+ (NSFont*)bodyFont { return [NSFont systemFontOfSize:14 weight:NSFontWeightRegular]; }
+ (NSFont*)captionFont { return [NSFont systemFontOfSize:12 weight:NSFontWeightRegular]; }
+ (NSFont*)microFont { return [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold]; }
+ (NSFont*)semiboldFontOfSize:(CGFloat)size { return [NSFont systemFontOfSize:size weight:NSFontWeightSemibold]; }
+ (NSFont*)mediumFontOfSize:(CGFloat)size { return [NSFont systemFontOfSize:size weight:NSFontWeightMedium]; }

+ (CGFloat)xs { return 4.0; }
+ (CGFloat)gap { return 8.0; }
+ (CGFloat)inset { return 16.0; }
+ (CGFloat)cardInset { return 20.0; }

+ (NSView*)cardView { return [[AscoltoCardView alloc] initWithFrame:NSZeroRect]; }

+ (AscoltoStatusPill*)statusPill:(NSString*)text tone:(AscoltoTone)toneKind {
    AscoltoStatusPill* pill = [[AscoltoStatusPill alloc] initWithFrame:NSZeroRect];
    [pill setText:text tone:toneKind];
    return pill;
}
/* Kept for callers that own a plain view; the appearance-aware card is cardView. */
+ (void)styleCard:(NSView*)view { view.wantsLayer = YES; view.layer.cornerRadius = 14.0; }

+ (NSTextField*)label:(NSString*)text font:(NSFont*)font color:(NSColor*)color {
    NSTextField* label = [NSTextField wrappingLabelWithString:text ?: @""];
    label.font = font;
    label.textColor = color;
    label.selectable = NO;
    return label;
}

+ (NSView*)ruleView { return [[AscoltoRuleView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)]; }

+ (NSImage*)symbolNamed:(NSString*)symbolName pointSize:(CGFloat)size weight:(NSFontWeight)weight {
    NSImage* image = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:symbolName];
    if (!image) return nil;
    NSImageSymbolConfiguration* configuration = [NSImageSymbolConfiguration configurationWithPointSize:size weight:weight];
    return [image imageWithSymbolConfiguration:configuration];
}

+ (NSView*)statusBadge:(AscoltoTone)toneKind symbol:(NSString*)symbolName {
    AscoltoBadgeView* badge = [[AscoltoBadgeView alloc] initWithFrame:NSMakeRect(0, 0, 26, 26)];
    badge.tone = toneKind;
    badge.symbolView.contentTintColor = [AscoltoTheme toneInk:toneKind];
    NSImage* symbol = [self symbolNamed:symbolName pointSize:11 weight:NSFontWeightSemibold];
    badge.symbolView.image = symbol;
    return badge;
}

@end
