#import "calls.h"
#import "theme.h"
#import "strings.h"
#import "history.h"
#import "player.h"
#import "live_panel.h"
#import "image_capture.h"
#import <Quartz/Quartz.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "ascolto.h"
#include "ascolto/ai_settings.h"
#include "ascolto/retranscribe.h"

/* The transcript tab's drop handling, implemented by the controller. */
@protocol AscoltoTranscriptDrop <NSObject>
- (NSDragOperation)transcriptDraggingUpdated:(id<NSDraggingInfo>)info;
- (void)transcriptDraggingExited;
- (BOOL)transcriptPerformDrag:(id<NSDraggingInfo>)info;
@end

/* Top-left origin so the list starts at the top of the scroll area. */
@interface AscoltoCallsDocument : NSView
/* The transcript tab receives image drops through its document. */
@property (nonatomic, weak) id<AscoltoTranscriptDrop> dropTarget;
@end
/* A borderless button that reads as a link: the pointer becomes a hand. */
@interface AscoltoFileLink : NSButton
@end

@implementation AscoltoFileLink
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor];
}
@end

@implementation AscoltoCallsDocument
- (BOOL)isFlipped { return YES; }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info { return [self draggingUpdated:info]; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
    return self.dropTarget ? [self.dropTarget transcriptDraggingUpdated:info] : NSDragOperationNone;
}
- (void)draggingExited:(id<NSDraggingInfo>)info {
    (void)info;
    [self.dropTarget transcriptDraggingExited];
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    return [self.dropTarget transcriptPerformDrag:info];
}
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

/* Cancellation token for audio preparation: closing the window must not leave
 * a decode running behind the queue commit. */
@interface AscoltoRetranscriptionPreparation : NSObject
@property (atomic) BOOL cancelled;
@end
@implementation AscoltoRetranscriptionPreparation
@end

static bool retranscriptionCancelled(void* context) {
    return [(__bridge AscoltoRetranscriptionPreparation*)context cancelled];
}

/* Work after capture comes first: until it ends the card says where the call
 * is instead of what it will have. */
static NSString* ascolto_processing_text(AscoltoCallRecord* record) {
    NSString* stage = record.processingStage ?: @"";
    if ([stage isEqual:@"queued"]) return ASTR(@"Waiting to transcribe");
    if ([stage isEqual:@"transcribing"])
        return [NSString stringWithFormat:ASTR(@"Transcribing %ld%%"), (long)record.processingPercent];
    if ([stage isEqual:@"compressing"]) return ASTR(@"Compressing audio");
    return nil;
}

static NSString* ascolto_status_text(AscoltoCallRecord* record) {
    NSString* processing = ascolto_processing_text(record);
    if (processing.length) return processing;
    if (record.recapPath.length) return ASTR(@"Recap ready");
    if (record.translationTurns > 0) return ASTR(@"Translated");
    if (record.transcriptPath.length) return ASTR(@"Transcribed");
    return ASTR(@"Audio only");
}

/* One call: title first, then duration, participants and state. Only the
 * audio-only state carries a colour. */
@interface AscoltoCallCardView : NSView
@property (nonatomic, strong) AscoltoCallRecord* record;
@property (nonatomic, copy) void (^selection)(AscoltoCallRecord* record);
@property (nonatomic, copy) NSMenu* (^contextMenu)(AscoltoCallRecord* record);
/* Long press starts the multiple selection with this card. */
@property (nonatomic, copy) void (^longPressed)(AscoltoCallRecord* record);
@property (nonatomic, assign) BOOL checked;
- (instancetype)initWithRecord:(AscoltoCallRecord*)record time:(NSString*)time;
@end
@implementation AscoltoCallCardView {
    BOOL _pressHandled;
}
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
    if (ascolto_processing_text(record).length) {
        [meta addAttribute:NSForegroundColorAttributeName value:NSColor.controlAccentColor
                     range:[metaText rangeOfString:status options:NSBackwardsSearch]];
    } else if (!record.recapPath.length && !record.translationPath.length && !record.transcriptPath.length) {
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
    NSPressGestureRecognizer* press = [[NSPressGestureRecognizer alloc] initWithTarget:self action:@selector(pressed:)];
    press.minimumPressDuration = 0.5;
    [self addGestureRecognizer:press];
    return self;
}
- (void)selected:(id)sender {
    (void)sender;
    /* The mouse-up that ends a long press is not also a click. */
    if (_pressHandled) { _pressHandled = NO; return; }
    if (self.selection) self.selection(self.record);
}
- (void)pressed:(NSPressGestureRecognizer*)sender {
    if (sender.state != NSGestureRecognizerStateBegan) return;
    _pressHandled = YES;
    if (self.longPressed) self.longPressed(self.record);
}
- (void)setChecked:(BOOL)checked {
    _checked = checked;
    self.accessibilitySelected = checked;
    [self setNeedsDisplay:YES];
}
/* Right click (or Control-click) offers the card's quick actions in place. */
- (NSMenu*)menuForEvent:(NSEvent*)event {
    (void)event;
    return self.contextMenu ? self.contextMenu(self.record) : nil;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGFloat inset = self.checked ? 1 : 0.5;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, inset, inset) xRadius:16 yRadius:16];
    [(self.checked ? [AscoltoTheme toneFill:AscoltoToneSuccess] : [AscoltoTheme card]) setFill];
    [path fill];
    [(self.checked ? AscoltoTheme.accent : [AscoltoTheme rule]) setStroke];
    path.lineWidth = self.checked ? 2 : 1;
    [path stroke];
}
@end

/* Three vertical dots: "ellipsis.vertical" only exists on newer macOS, and the
 * header's overflow menu must look the same on every supported version. */
static NSImage* verticalEllipsisImage(void) {
    NSImage* image = [NSImage imageWithSize:NSMakeSize(16, 16) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        (void)rect;
        [NSColor.blackColor setFill];
        for (int index = 0; index < 3; index++)
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(6.5, 2 + index * 5, 3, 3)] fill];
        return YES;
    }];
    image.template = YES;
    return image;
}

/* Icon-only header action: quiet tile, tooltip and accessibility label. */
@interface AscoltoIconButton : NSButton
/* Tile colour; the quiet field fill when nil. */
@property (nonatomic, strong) NSColor* fillColor;
@property (nonatomic, assign) CGFloat cornerRadius;
+ (instancetype)symbol:(NSString*)symbol accessibilityLabel:(NSString*)label target:(id)target action:(SEL)action;
@end

/* Red on pink action for a destructive confirmation (design board). */
@interface AscoltoDestructiveButton : AscoltoButton
@end

/* AscoltoButton styles itself privately; the destructive variant keeps drawing
 * its own colours across appearance changes. */
@interface AscoltoButton (CallsStyle)
- (void)applyStyle;
@end

@implementation AscoltoDestructiveButton
+ (instancetype)title:(NSString*)title target:(id)target action:(SEL)action {
    AscoltoDestructiveButton* button = [[self alloc] initWithFrame:NSZeroRect];
    button.target = target;
    button.action = action;
    button.style = AscoltoButtonStylePlain;
    button.bordered = NO;
    button.wantsLayer = YES;
    button.layer.cornerRadius = 10;
    button.focusRingType = NSFocusRingTypeNone;
    [button setTitle:title];
    return button;
}
- (void)applyStyle {
    [super applyStyle];
    NSMutableParagraphStyle* centred = [[NSMutableParagraphStyle alloc] init];
    centred.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title attributes:@{
        NSForegroundColorAttributeName: [AscoltoTheme toneInk:AscoltoToneRequired],
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
        NSParagraphStyleAttributeName: centred,
    }];
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = [AscoltoTheme toneFill:AscoltoToneRequired].CGColor;
        self.layer.borderWidth = 0;
    }];
}
@end

@implementation AscoltoIconButton
/* NSButton reserves bezel margins around its alignment rect; these buttons draw
 * their own shape, so the constrained size must be the drawn size. */
- (NSEdgeInsets)alignmentRectInsets { return NSEdgeInsetsZero; }
+ (instancetype)symbol:(NSString*)symbol accessibilityLabel:(NSString*)label target:(id)target action:(SEL)action {
    AscoltoIconButton* button = [AscoltoIconButton buttonWithTitle:@"" target:target action:action];
    button.bordered = NO;
    button.wantsLayer = YES;
    button.layer.cornerRadius = 10;
    button.focusRingType = NSFocusRingTypeNone;
    button.image = [AscoltoTheme symbolNamed:symbol pointSize:14 weight:NSFontWeightMedium];
    button.imageScaling = NSImageScaleProportionallyDown;
    button.contentTintColor = AscoltoTheme.ink;
    button.toolTip = label;
    button.accessibilityLabel = label;
    [button.widthAnchor constraintEqualToConstant:36].active = YES;
    [button.heightAnchor constraintEqualToConstant:36].active = YES;
    [button updateFill];
    return button;
}
- (void)setFillColor:(NSColor*)color {
    _fillColor = color;
    [self updateFill];
}
- (void)setCornerRadius:(CGFloat)radius {
    _cornerRadius = radius;
    self.layer.cornerRadius = radius;
}
- (void)updateFill {
    NSColor* fill = self.fillColor ?: AscoltoTheme.field;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = fill.CGColor;
    }];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateFill]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self updateFill]; }
@end

/* Pause and stop in the header of the call being recorded. They mirror the
 * recording card: pause acts at once, stop asks for a second click and shows
 * "End?". The controller updates both from the copied snapshot, so the card and
 * the header never disagree. */
@interface AscoltoHeaderRecordingButton : NSButton
@property (nonatomic, strong) NSColor* fillColor;
@property (nonatomic, strong) NSColor* inkColor;
@property (nonatomic, strong) NSLayoutConstraint* widthConstraint;
- (void)setSymbol:(NSString*)symbol pointSize:(CGFloat)size;
- (void)setConfirming:(BOOL)confirming;
@end
@implementation AscoltoHeaderRecordingButton {
    BOOL _confirming;
}
/* NSButton reserves bezel margins around its alignment rect; these buttons draw
 * their own shape, so the constrained size must be the drawn size. */
- (NSEdgeInsets)alignmentRectInsets { return NSEdgeInsetsZero; }
- (void)updateFill {
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = (self.fillColor ?: AscoltoTheme.field).CGColor;
        self.contentTintColor = self.inkColor ?: AscoltoTheme.ink;
    }];
}
- (void)setFillColor:(NSColor*)color {
    _fillColor = color;
    [self updateFill];
}
- (void)setInkColor:(NSColor*)color {
    _inkColor = color;
    [self updateFill];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateFill]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self updateFill]; }
- (void)setSymbol:(NSString*)symbol pointSize:(CGFloat)size {
    self.image = [AscoltoTheme symbolNamed:symbol pointSize:size weight:NSFontWeightSemibold];
}
/* A session action is unavailable while the call saves: dim it like the other
 * buttons instead of leaving it looking clickable. */
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.alphaValue = enabled ? 1 : 0.5;
}
- (void)setConfirming:(BOOL)confirming {
    if (_confirming == confirming && self.toolTip.length) return;
    _confirming = confirming;
    self.widthConstraint.constant = confirming ? 94 : 36;
    self.imagePosition = confirming ? NSImageLeft : NSImageOnly;
    self.imageHugsTitle = confirming;
    [self setSymbol:@"stop.fill" pointSize:(confirming ? 11 : 15)];
    NSString* title = confirming ? [@"\u2009" stringByAppendingString:ASTR(@"End?")] : @"";
    self.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
        NSForegroundColorAttributeName: self.inkColor ?: AscoltoTheme.ink,
        NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold],
    }];
    NSString* label = confirming ? ASTR(@"End?") : ASTR(@"Stop");
    self.toolTip = label;
    self.accessibilityLabel = label;
}
@end

static NSString* ascolto_trimmed(NSString* text) {
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL ascolto_file_exists(NSString* path) {
    return path.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:path];
}

/* Day heading shared by the header meta and the activity rows. */
static NSString* ascolto_day_text(NSDate* date, NSDateFormatter* medium) {
    if (!date) return @"—";
    NSCalendar* calendar = NSCalendar.currentCalendar;
    if ([calendar isDateInToday:date]) return ASTR(@"Today");
    if ([calendar isDateInYesterday:date]) return ASTR(@"Yesterday");
    return [medium stringFromDate:date];
}

/* Turn times are offsets inside the recording, like the audio timeline. */
static NSString* ascolto_turn_time(int64_t milliseconds) {
    NSInteger seconds = (NSInteger)MAX((int64_t)0, milliseconds / 1000);
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)(seconds / 60), (long)(seconds % 60)];
}

/* The live header keeps "MM:SS" with minutes growing past 99 on a long call. */
static int64_t ascolto_live_turn_ms(NSString* time) {
    int64_t seconds = 0;
    for (NSString* part in [(time ?: @"") componentsSeparatedByString:@":"])
        seconds = seconds * 60 + MAX(0, part.integerValue);
    return seconds * 1000;
}

/* The audio bar keeps hours only when a call needs them. */
static NSString* ascolto_audio_time(double seconds) {
    NSInteger total = (NSInteger)MAX(0, llround(seconds));
    if (total >= 3600)
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)(total / 3600), (long)((total / 60) % 60), (long)(total % 60)];
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

static NSString* ascolto_initial(NSString* name) {
    return name.length ? [[name substringToIndex:1] uppercaseString] : @"?";
}

/* Round action inside the recording card. It draws its own fill and border so
 * the white pause ring and the red stop stay the same on every appearance. */
@interface AscoltoRecordingButton : NSButton
@property (nonatomic, strong) NSColor* fillColor;
@property (nonatomic, strong) NSColor* strokeColor;
@property (nonatomic, assign) CGFloat strokeWidth;
@property (nonatomic, assign) CGFloat cornerRadius;
@end
@implementation AscoltoRecordingButton
/* NSButton reserves bezel margins around its alignment rect; these buttons draw
 * their own shape, so the constrained size must be the drawn size. */
- (NSEdgeInsets)alignmentRectInsets { return NSEdgeInsetsZero; }
- (void)drawRect:(NSRect)dirtyRect {
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                         xRadius:self.cornerRadius yRadius:self.cornerRadius];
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

/* The call being recorded, first in the list: pink card, elapsed time in the
 * status line, pause that acts at once and a stop that asks for a second click.
 * It reads a copied snapshot only, so the list never touches the session. */
@interface AscoltoRecordingCardView : AscoltoFillView <NSGestureRecognizerDelegate>
@property (nonatomic, copy) void (^openPressed)(void);
@property (nonatomic, copy) void (^pausePressed)(void);
@property (nonatomic, copy) void (^stopPressed)(void);
- (instancetype)initWithValues:(NSDictionary*)values;
- (void)updateWithValues:(NSDictionary*)values;
- (void)setStopConfirming:(BOOL)confirming;
@end
@implementation AscoltoRecordingCardView {
    NSTextField* _titleLabel;
    NSTextField* _statusLabel;
    AscoltoFillView* _dot;
    AscoltoRecordingButton* _pauseButton;
    AscoltoRecordingButton* _stopButton;
    NSLayoutConstraint* _stopWidth;
    BOOL _stopConfirming;
}
- (void)opened:(id)sender {
    (void)sender;
    if (self.openPressed) self.openPressed();
}
- (BOOL)gestureRecognizer:(NSGestureRecognizer*)recognizer shouldAttemptToRecognizeWithEvent:(NSEvent*)event {
    (void)recognizer;
    if (!self.superview) return YES;
    NSPoint point = [self.superview convertPoint:event.locationInWindow fromView:nil];
    for (NSView* hit = [self hitTest:point]; hit && hit != self; hit = hit.superview)
        if ([hit isKindOfClass:NSButton.class]) return NO;
    return YES;
}
- (instancetype)initWithValues:(NSDictionary*)values {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    self.identifier = @"recordingCard";
    /* Like every card, a click opens the call; pause and stop keep their own. */
    NSClickGestureRecognizer* open = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(opened:)];
    open.delegate = self;
    [self addGestureRecognizer:open];
    self.fillColor = [AscoltoTheme toneFill:AscoltoToneRequired];
    self.borderColor = [AscoltoTheme toneBorder:AscoltoToneRequired];
    self.borderWidth = 1;
    self.cornerRadius = 16;
    self.topLeftOrigin = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = [AscoltoTheme label:@"" font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
    _titleLabel.identifier = @"recordingTitle";
    _titleLabel.maximumNumberOfLines = 1;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.cell.truncatesLastVisibleLine = YES;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_titleLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

    _dot = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    _dot.fillColor = [AscoltoTheme toneInk:AscoltoToneRequired];
    _dot.cornerRadius = 3;
    _dot.translatesAutoresizingMaskIntoConstraints = NO;
    [_dot.widthAnchor constraintEqualToConstant:6].active = YES;
    [_dot.heightAnchor constraintEqualToConstant:6].active = YES;

    _statusLabel = [AscoltoTheme label:@"" font:[AscoltoTheme mediumFontOfSize:12]
                                 color:[AscoltoTheme toneInk:AscoltoToneRequired]];
    _statusLabel.identifier = @"recordingStatus";
    _statusLabel.maximumNumberOfLines = 1;
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* statusRow = [NSStackView stackViewWithViews:@[_dot, _statusLabel]];
    statusRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    statusRow.alignment = NSLayoutAttributeCenterY;
    statusRow.spacing = 6;
    statusRow.translatesAutoresizingMaskIntoConstraints = NO;

    _pauseButton = [[AscoltoRecordingButton alloc] initWithFrame:NSZeroRect];
    _pauseButton.identifier = @"recordingPause";
    _pauseButton.bordered = NO;
    _pauseButton.focusRingType = NSFocusRingTypeNone;
    _pauseButton.fillColor = AscoltoTheme.card;
    _pauseButton.strokeColor = [AscoltoTheme toneBorder:AscoltoToneRequired];
    _pauseButton.strokeWidth = 1.5;
    _pauseButton.cornerRadius = 17;
    _pauseButton.imageScaling = NSImageScaleProportionallyDown;
    _pauseButton.target = self;
    _pauseButton.action = @selector(pauseAction:);
    _pauseButton.translatesAutoresizingMaskIntoConstraints = NO;

    _stopButton = [[AscoltoRecordingButton alloc] initWithFrame:NSZeroRect];
    _stopButton.identifier = @"recordingStop";
    _stopButton.bordered = NO;
    _stopButton.focusRingType = NSFocusRingTypeNone;
    _stopButton.fillColor = [AscoltoTheme toneInk:AscoltoToneRequired];
    _stopButton.cornerRadius = 17;
    _stopButton.contentTintColor = NSColor.whiteColor;
    _stopButton.imageScaling = NSImageScaleProportionallyDown;
    _stopButton.target = self;
    _stopButton.action = @selector(stopAction:);
    _stopButton.translatesAutoresizingMaskIntoConstraints = NO;

    [self addSubview:_titleLabel];
    [self addSubview:statusRow];
    [self addSubview:_pauseButton];
    [self addSubview:_stopButton];
    _stopWidth = [_stopButton.widthAnchor constraintEqualToConstant:34];
    [NSLayoutConstraint activateConstraints:@[
        [_pauseButton.widthAnchor constraintEqualToConstant:34],
        [_pauseButton.heightAnchor constraintEqualToConstant:34],
        [_stopButton.heightAnchor constraintEqualToConstant:34],
        _stopWidth,
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:9],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:_pauseButton.leadingAnchor constant:-12],
        [statusRow.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [statusRow.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:3],
        [statusRow.trailingAnchor constraintLessThanOrEqualToAnchor:_pauseButton.leadingAnchor constant:-12],
        [statusRow.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-10],
        [_stopButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20],
        [_stopButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_pauseButton.trailingAnchor constraintEqualToAnchor:_stopButton.leadingAnchor constant:-10],
        [_pauseButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    [self updateWithValues:values];
    [self setStopConfirming:NO];
    return self;
}
- (void)updateWithValues:(NSDictionary*)values {
    NSString* title = [values[@"callTitle"] isKindOfClass:NSString.class] ? values[@"callTitle"] : @"";
    _titleLabel.stringValue = title.length ? title : ASTR(@"Current call");
    NSInteger state = [values[@"state"] integerValue];
    NSString* time = ascolto_audio_time([values[@"elapsed"] doubleValue]);
    _statusLabel.stringValue = state == ASCOLTO_STATE_STOPPING ? ASTR(@"Saving…")
        : [values[@"paused"] boolValue]
            ? [NSString stringWithFormat:@"%@ · %@", ASTR(@"Paused"), time]
            : [NSString stringWithFormat:ASTR(@"Recording · %@"), time];
    BOOL paused = [values[@"paused"] boolValue];
    _pauseButton.image = [AscoltoTheme symbolNamed:(paused ? @"play.fill" : @"pause.fill")
                                          pointSize:13 weight:NSFontWeightBold];
    _pauseButton.contentTintColor = [AscoltoTheme toneInk:AscoltoToneRequired];
    NSString* pauseLabel = paused ? ASTR(@"Continue") : ASTR(@"Pause");
    _pauseButton.toolTip = pauseLabel;
    _pauseButton.accessibilityLabel = pauseLabel;
    BOOL saving = state == ASCOLTO_STATE_STOPPING;
    _pauseButton.enabled = !saving;
    _stopButton.enabled = !saving;
    if (saving) [self setStopConfirming:NO];
    self.accessibilityLabel = [NSString stringWithFormat:@"%@ · %@", _titleLabel.stringValue, _statusLabel.stringValue];
}
- (void)setStopConfirming:(BOOL)confirming {
    if (_stopConfirming == confirming && _stopButton.toolTip.length) return;
    _stopConfirming = confirming;
    _stopWidth.constant = confirming ? 108 : 34;
    _stopButton.cornerRadius = 17;
    _stopButton.imagePosition = confirming ? NSImageLeft : NSImageOnly;
    _stopButton.imageHugsTitle = confirming;
    _stopButton.image = [AscoltoTheme symbolNamed:@"stop.fill" pointSize:(confirming ? 10 : 12)
                                             weight:(confirming ? NSFontWeightSemibold : NSFontWeightBold)];
    _stopButton.contentTintColor = NSColor.whiteColor;
    NSString* title = confirming ? [@"\u2009" stringByAppendingString:ASTR(@"End?")] : @"";
    _stopButton.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
        NSForegroundColorAttributeName: NSColor.whiteColor,
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
    }];
    NSString* label = confirming ? ASTR(@"End?") : ASTR(@"Stop");
    _stopButton.toolTip = label;
    _stopButton.accessibilityLabel = label;
}
- (void)pauseAction:(id)sender {
    (void)sender;
    if (self.pausePressed) self.pausePressed();
}
- (void)stopAction:(id)sender {
    (void)sender;
    if (self.stopPressed) self.stopPressed();
}
@end

/* Readings show the words; timing citations stay in the saved recap. */
static NSString* ascolto_without_citations(NSString* text) {
    NSRegularExpression* expression = [NSRegularExpression regularExpressionWithPattern:@"\\[[0-9][^\\]]*\\]" options:0 error:NULL];
    NSString* stripped = expression ? [expression stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""] : text;
    return ascolto_trimmed(stripped);
}

/* Section identity stays English so the parser never depends on the copy. */
static NSString* ascolto_summary_section(NSString* heading) {
    NSString* key = heading.lowercaseString;
    if ([key hasPrefix:@"tl;dr"] || [key hasPrefix:@"summary"] || [key hasPrefix:@"sintesi"]) return @"summary";
    if ([key hasPrefix:@"decision"]) return @"decisions";
    if ([key hasPrefix:@"action"] || [key hasPrefix:@"azion"]) return @"actions";
    if ([key hasPrefix:@"open question"] || [key hasPrefix:@"punti aperti"]) return @"questions";
    if ([key hasPrefix:@"risk"] || [key hasPrefix:@"rischi"]) return @"risks";
    if ([key hasPrefix:@"number"] || [key hasPrefix:@"numer"]) return @"numbers";
    return @"other";
}

static NSString* ascolto_summary_heading(NSString* heading) {
    NSString* section = ascolto_summary_section(heading);
    if ([section isEqual:@"summary"]) return ASTR(@"Summary");
    if ([section isEqual:@"decisions"]) return ASTR(@"Decisions");
    if ([section isEqual:@"actions"]) return ASTR(@"Actions");
    if ([section isEqual:@"questions"]) return ASTR(@"Open questions");
    if ([section isEqual:@"risks"]) return ASTR(@"Risks and concerns");
    if ([section isEqual:@"numbers"]) return ASTR(@"Numbers, dates and names to verify");
    return heading;
}

/* One turn row. The turn being played carries the board's soft green fill and
 * its accent bar; VoiceOver hears the same state instead of a colour. */
@interface AscoltoTurnView : AscoltoFillView
@property (nonatomic, strong) AscoltoFillView* accentBar;
/* The words, replaced by an editor while the turn is corrected. */
@property (nonatomic, weak) NSTextField* bodyField;
@property (nonatomic, copy) NSMenu* (^contextMenu)(void);
@property (nonatomic, assign) NSInteger turnIndex;
@property (nonatomic, assign) int64_t startMS;
@property (nonatomic, assign, getter=isCurrent) BOOL current;
@end

@implementation AscoltoTurnView
- (void)setCurrent:(BOOL)current {
    if (_current == current) return;
    _current = current;
    self.fillColor = current ? AscoltoTheme.highlight : nil;
    self.accentBar.hidden = !current;
    self.accessibilityValue = current ? ASTR(@"Playing now") : nil;
}
- (NSMenu*)menuForEvent:(NSEvent*)event {
    NSMenu* menu = self.contextMenu ? self.contextMenu() : nil;
    return menu ?: [super menuForEvent:event];
}
@end

#include "calls_media_views.inc"

/* Timeline: speaker segments above the track, elapsed progress and the thumb.
 * Clicking or dragging seeks, like the control it looks like. */
@interface AscoltoAudioTimeline : NSView
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) double position;
@property (nonatomic, copy) NSArray<AscoltoCallTurn*>* turns;
@property (nonatomic, copy) NSArray<NSNumber*>* slots;
@property (nonatomic, copy) void (^seek)(double seconds);
@end

@implementation AscoltoAudioTimeline
- (BOOL)isFlipped { return YES; }
- (void)setPosition:(double)position {
    _position = position;
    [self setNeedsDisplay:YES];
}
- (void)setDuration:(double)duration {
    _duration = duration;
    [self setNeedsDisplay:YES];
}
- (void)setTurns:(NSArray<AscoltoCallTurn*>*)turns {
    _turns = [turns copy];
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGFloat width = NSWidth(self.bounds);
    if (width <= 0) return;
    CGFloat trackY = NSHeight(self.bounds) - 9;
    [[AscoltoTheme rule] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, trackY, width, 4) xRadius:2 yRadius:2] fill];
    double duration = self.duration;
    CGFloat thumbX = width * (duration > 0 ? MIN(1, MAX(0, self.position / duration)) : 0);
    if (thumbX > 1) {
        [[AscoltoTheme accent] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, trackY, thumbX, 4) xRadius:2 yRadius:2] fill];
    }
    /* One segment per uninterrupted speaker block, on the recording's timeline. */
    NSArray<AscoltoCallTurn*>* turns = self.turns ?: @[];
    NSUInteger index = 0;
    while (duration > 0 && index < turns.count) {
        NSString* label = turns[index].speakerLabel ?: @"";
        NSUInteger last = index;
        while (last + 1 < turns.count && [(turns[last + 1].speakerLabel ?: @"") isEqual:label]) last++;
        double start = turns[index].startMS / 1000.0;
        double stop = MAX(turns[last].endMS / 1000.0, start + 0.2);
        CGFloat x = width * MIN(1, MAX(0, start / duration));
        CGFloat segment = MAX(6, width * MIN(1, stop / duration) - x);
        NSInteger slot = index < self.slots.count ? self.slots[index].integerValue : 0;
        [[AscoltoTheme speakerSegment:slot] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(MIN(x, width - segment), 1, segment, 5)
                                         xRadius:2.5 yRadius:2.5] fill];
        index = last + 1;
    }
    CGFloat diameter = 14;
    NSRect thumb = NSMakeRect(MIN(MAX(thumbX - diameter / 2, 0), MAX(0, width - diameter)),
                              trackY + 2 - diameter / 2, diameter, diameter);
    [[AscoltoTheme primary] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:thumb] fill];
}
- (void)seekToEvent:(NSEvent*)event {
    CGFloat width = NSWidth(self.bounds);
    if (width <= 0 || self.duration <= 0) return;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    double fraction = MIN(1, MAX(0, point.x / width));
    if (self.seek) self.seek(fraction * self.duration);
}
- (void)mouseDown:(NSEvent*)event { [self seekToEvent:event]; }
- (void)mouseDragged:(NSEvent*)event { [self seekToEvent:event]; }
- (BOOL)acceptsFirstMouse:(NSEvent*)event { (void)event; return YES; }
@end

/* The call's audio bar. It reads the player, so one refresh call after any
 * change is enough to show play/pause, time, progress and speed. */
@interface AscoltoAudioBar : NSView
@property (nonatomic, weak) AscoltoCallPlayer* player;
@property (nonatomic, strong) AscoltoAudioTimeline* timeline;
@property (nonatomic, strong) AscoltoIconButton* playButton;
@property (nonatomic, strong) AscoltoButton* speedButton;
@property (nonatomic, strong) NSTextField* elapsed;
@property (nonatomic, strong) NSTextField* total;
- (instancetype)initWithPlayer:(AscoltoCallPlayer*)player turns:(NSArray<AscoltoCallTurn*>*)turns
                         slots:(NSArray<NSNumber*>*)slots target:(id)target;
- (void)refresh;
@end

/* "−10" and "+10": words on screen, a sentence for VoiceOver. */
static AscoltoButton* ascolto_skip_button(NSString* title, NSString* label, id target, SEL action) {
    AscoltoButton* button = [AscoltoButton title:title style:AscoltoButtonStyleText target:target action:action];
    button.toolTip = label;
    button.accessibilityLabel = label;
    [button.heightAnchor constraintEqualToConstant:28].active = YES;
    [button.widthAnchor constraintGreaterThanOrEqualToConstant:32].active = YES;
    return button;
}

@implementation AscoltoAudioBar

- (instancetype)initWithPlayer:(AscoltoCallPlayer*)player turns:(NSArray<AscoltoCallTurn*>*)turns
                         slots:(NSArray<NSNumber*>*)slots target:(id)target {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    _player = player;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.identifier = @"audioBar";

    AscoltoIconButton* play = [AscoltoIconButton symbol:@"play.fill" accessibilityLabel:ASTR(@"Play")
                                                  target:target action:@selector(togglePlayback:)];
    play.identifier = @"audioPlay";
    play.fillColor = AscoltoTheme.primaryButton;
    play.cornerRadius = 18;
    play.contentTintColor = NSColor.whiteColor;
    _playButton = play;

    AscoltoButton* back = ascolto_skip_button(@"\u221210", ASTR(@"10 seconds back"), target, @selector(skipBackward:));
    back.identifier = @"audioBack";
    AscoltoButton* forward = ascolto_skip_button(@"+10", ASTR(@"10 seconds forward"), target, @selector(skipForward:));
    forward.identifier = @"audioForward";

    _elapsed = [AscoltoTheme label:@"00:00" font:[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]
                             color:AscoltoTheme.muted];
    _elapsed.identifier = @"audioElapsed";
    _elapsed.alignment = NSTextAlignmentRight;
    [_elapsed.widthAnchor constraintGreaterThanOrEqualToConstant:42].active = YES;
    _total = [AscoltoTheme label:@"00:00" font:[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]
                           color:AscoltoTheme.muted];
    _total.identifier = @"audioTotal";
    [_total.widthAnchor constraintGreaterThanOrEqualToConstant:42].active = YES;

    _timeline = [[AscoltoAudioTimeline alloc] initWithFrame:NSZeroRect];
    _timeline.translatesAutoresizingMaskIntoConstraints = NO;
    _timeline.identifier = @"audioTimeline";
    _timeline.turns = turns;
    _timeline.slots = slots;
    _timeline.duration = player.duration;
    [_timeline.heightAnchor constraintEqualToConstant:26].active = YES;
    [_timeline setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    __weak AscoltoCallPlayer* weakPlayer = player;
    __weak AscoltoAudioBar* weakSelf = self;
    _timeline.seek = ^(double seconds) {
        [weakPlayer seekTo:seconds];
        [weakSelf refresh];
        if (weakPlayer.onTick) weakPlayer.onTick();
    };

    _speedButton = [AscoltoButton title:@"1\u00d7" style:AscoltoButtonStylePlain target:target action:@selector(cyclePlaybackSpeed:)];
    _speedButton.identifier = @"audioSpeed";
    _speedButton.toolTip = ASTR(@"Playback speed");
    _speedButton.accessibilityLabel = ASTR(@"Playback speed");
    _speedButton.layer.cornerRadius = 14;
    [_speedButton.heightAnchor constraintEqualToConstant:28].active = YES;
    [_speedButton.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

    NSStackView* row = [NSStackView stackViewWithViews:@[play, back, forward, _elapsed, _timeline, _total, _speedButton]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 8;
    [row setCustomSpacing:12 afterView:play];
    [row setCustomSpacing:2 afterView:back];
    [row setCustomSpacing:12 afterView:forward];
    [row setCustomSpacing:10 afterView:_elapsed];
    [row setCustomSpacing:10 afterView:_timeline];
    [row setCustomSpacing:16 afterView:_total];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:22],
        [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-22],
        [row.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    return self;
}

- (void)refresh {
    AscoltoCallPlayer* player = self.player;
    if (!player) return;
    BOOL playing = player.playing;
    NSString* action = ASTR(playing ? @"Pause" : @"Play");
    self.playButton.image = [AscoltoTheme symbolNamed:playing ? @"pause.fill" : @"play.fill"
                                               pointSize:14 weight:NSFontWeightSemibold];
    self.playButton.toolTip = action;
    self.playButton.accessibilityLabel = action;
    self.elapsed.stringValue = ascolto_audio_time(player.position);
    self.total.stringValue = ascolto_audio_time(player.duration);
    self.timeline.duration = player.duration;
    self.timeline.position = player.position;
    NSString* speed = [NSString stringWithFormat:@"%g\u00d7", player.rate];
    if (![self.speedButton.title isEqual:speed]) self.speedButton.title = speed;
    self.speedButton.accessibilityLabel = [NSString stringWithFormat:@"%@ %@", ASTR(@"Playback speed"), speed];
}

/* The band shares the card's bottom corners, keeps its own fill and is closed
 * by the rule the board puts above it. */
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    NSBezierPath* rounded = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:14 yRadius:14];
    [NSGraphicsContext saveGraphicsState];
    [rounded addClip];
    [[AscoltoTheme screen] setFill];
    NSRectFill(bounds);
    [NSGraphicsContext restoreGraphicsState];
    [[AscoltoTheme screen] setFill];
    NSRectFill(NSMakeRect(0, NSHeight(bounds) - 14, NSWidth(bounds), 14));
    [[AscoltoTheme rule] setFill];
    NSRectFill(NSMakeRect(0, NSHeight(bounds) - 1, NSWidth(bounds), 1));
}

@end

/* One segment of the Transcript tab's language selector: the selected view is a
 * white pill inside the track, the others plain text. */
@interface AscoltoSegmentButton : NSButton
@property (nonatomic, assign, getter=isSegmentSelected) BOOL segmentSelected;
@end

@implementation AscoltoSegmentButton

- (void)setSegmentSelected:(BOOL)selected {
    _segmentSelected = selected;
    [self applySegmentStyle];
}

- (void)applySegmentStyle {
    NSFont* font = [NSFont systemFontOfSize:12 weight:self.segmentSelected ? NSFontWeightSemibold : NSFontWeightMedium];
    NSMutableParagraphStyle* centred = [[NSMutableParagraphStyle alloc] init];
    centred.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title ?: @"" attributes:@{
        NSForegroundColorAttributeName: AscoltoTheme.ink,
        NSFontAttributeName: font,
        NSParagraphStyleAttributeName: centred,
    }];
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = (self.segmentSelected ? AscoltoTheme.card : NSColor.clearColor).CGColor;
        self.layer.borderWidth = self.segmentSelected ? 1 : 0;
        self.layer.borderColor = AscoltoTheme.rule.CGColor;
    }];
    self.accessibilityValue = self.segmentSelected ? ASTR(@"Selected") : nil;
}

- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self applySegmentStyle]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self applySegmentStyle]; }

@end

/* 8 bit / 16 bit inside the retranscription sheet: a neutral track with the
 * chosen package in a white pill, like the design (the system segmented
 * control would paint the selected segment in the accent colour). */
@interface AscoltoPrecisionSelector : AscoltoFillView
@property (nonatomic, strong) NSArray<AscoltoSegmentButton*>* segments;
@property (nonatomic, assign) NSInteger selectedBits;
/* Bitmask of the packages that are installed (8, 16 or both). */
@property (nonatomic, assign) NSInteger installedBits;
- (instancetype)initWithBits:(NSInteger)bits target:(id)target action:(SEL)action;
@end

@implementation AscoltoPrecisionSelector
- (instancetype)initWithBits:(NSInteger)bits target:(id)target action:(SEL)action {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    self.identifier = @"retranscribePrecision";
    self.fillColor = AscoltoTheme.field;
    self.cornerRadius = 8;
    self.topLeftOrigin = YES;
    NSArray<NSString*>* titles = @[@"8 bit", @"16 bit"];
    const int values[] = {8, 16};
    NSMutableArray<AscoltoSegmentButton*>* segments = [NSMutableArray array];
    for (NSInteger index = 0; index < 2; index++) {
        AscoltoSegmentButton* segment = [[AscoltoSegmentButton alloc] initWithFrame:NSMakeRect(2 + index * 63, 2, 63, 24)];
        segment.title = titles[index];
        segment.bordered = NO;
        segment.wantsLayer = YES;
        segment.layer.cornerRadius = 6;
        segment.focusRingType = NSFocusRingTypeNone;
        segment.target = target;
        segment.action = action;
        segment.tag = values[index];
        segment.identifier = [NSString stringWithFormat:@"retranscribePrecision:%d", values[index]];
        segment.accessibilityLabel = titles[index];
        [self addSubview:segment];
        [segments addObject:segment];
    }
    self.segments = segments;
    self.installedBits = bits;
    self.selectedBits = (bits & 8) ? 8 : 16;
    return self;
}
- (void)setInstalledBits:(NSInteger)bits {
    _installedBits = bits;
    for (AscoltoSegmentButton* segment in self.segments) {
        BOOL enabled = (bits & segment.tag) != 0;
        segment.enabled = enabled;
        segment.alphaValue = enabled ? 1 : 0.4;
    }
}
- (void)setSelectedBits:(NSInteger)bits {
    _selectedBits = bits;
    for (AscoltoSegmentButton* segment in self.segments) {
        segment.segmentSelected = segment.tag == bits;
        if (segment.tag == bits) self.accessibilityValue = segment.title;
    }
}
@end

/* Originale / Entrambi / Italiano for a call with live translation. The track
 * and its segments match the board; the buttons are the only controls. */
@interface AscoltoTranscriptSelector : AscoltoFillView
@property (nonatomic, assign) NSInteger mode;
@property (nonatomic, copy) NSArray<AscoltoSegmentButton*>* segments;
- (instancetype)initWithMode:(NSInteger)mode target:(id)target action:(SEL)action;
@end

@implementation AscoltoTranscriptSelector

- (instancetype)initWithMode:(NSInteger)mode target:(id)target action:(SEL)action {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    self.identifier = @"translationSelector";
    self.fillColor = AscoltoTheme.field;
    self.cornerRadius = 16;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray<NSString*>* titles = @[ASTR(@"Original"), ASTR(@"Both"), ASTR(@"Italian")];
    NSMutableArray<AscoltoSegmentButton*>* buttons = [NSMutableArray array];
    for (NSInteger index = 0; index < (NSInteger)titles.count; index++) {
        AscoltoSegmentButton* segment = [[AscoltoSegmentButton alloc] initWithFrame:NSZeroRect];
        segment.title = titles[index];
        segment.bordered = NO;
        segment.wantsLayer = YES;
        segment.layer.cornerRadius = 13;
        segment.focusRingType = NSFocusRingTypeNone;
        segment.translatesAutoresizingMaskIntoConstraints = NO;
        segment.target = target;
        segment.action = action;
        segment.tag = index;
        segment.identifier = [NSString stringWithFormat:@"translationMode:%ld", (long)index];
        segment.accessibilityLabel = titles[index];
        [segment.heightAnchor constraintEqualToConstant:28].active = YES;
        [segment.widthAnchor constraintGreaterThanOrEqualToConstant:74].active = YES;
        [buttons addObject:segment];
    }
    NSStackView* row = [NSStackView stackViewWithViews:buttons];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 0;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2],
        [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor constant:2],
        [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-2],
    ]];
    self.segments = buttons;
    self.mode = mode;
    return self;
}

- (void)setMode:(NSInteger)mode {
    _mode = mode;
    for (AscoltoSegmentButton* segment in self.segments) segment.segmentSelected = segment.tag == mode;
}

@end

@interface AscoltoCallsViewController () <NSTextFieldDelegate, NSTextViewDelegate, NSGestureRecognizerDelegate, QLPreviewPanelDataSource, AscoltoTranscriptDrop>
@property (nonatomic, strong) NSStackView* transcriptStack;
@property (nonatomic, strong) NSURL* previewURL;
@property (nonatomic, strong) NSView* confirmationOverlay;
@property (nonatomic, copy) void (^confirmationHandler)(void);
@property (nonatomic, strong) NSView* dropPlaceholder;
@property (nonatomic, weak) NSView* dropPlaceholderRow;
@property (nonatomic, strong) id pasteMonitor;
@property (nonatomic, strong) NSTextView* turnEditor;
@property (nonatomic, assign) NSInteger editingTurnIndex;
@property (nonatomic, copy) NSArray<AscoltoTurnEdit*>* historySteps;
@property (nonatomic, strong) AscoltoCallTurn* historyTurn;
@property (nonatomic, strong) NSPopover* historyPopover;
@property (nonatomic, assign) NSInteger speakerTurnIndex;
@property (nonatomic, assign) int64_t revealImageID;
@property (nonatomic, assign) int64_t revealImageSession;
@property (nonatomic, strong) NSTimer* actionMessageTimer;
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
@property (nonatomic, strong) NSDate* processingReloadAt;
@property (nonatomic, assign) int64_t pendingOpenSession;
@property (nonatomic, strong) NSDateFormatter* mediumDateFormatter;
@property (nonatomic, strong) NSDateFormatter* shortDateFormatter;
@property (nonatomic, strong) NSDateFormatter* shortTimeFormatter;
@property (nonatomic, strong) NSDateFormatter* weekdayFormatter;
@property (nonatomic, strong) NSDateFormatter* weekTimeFormatter;
@property (nonatomic, strong) NSDateFormatter* groupKeyFormatter;
@property (nonatomic, assign) BOOL loading;
/* Monotonic list request id: only the newest answer may render. */
@property (nonatomic, assign) NSUInteger loadGeneration;
@property (nonatomic, copy) NSString* queueSignature;
@property (nonatomic, assign) NSInteger detailTab;
@property (nonatomic, strong) AscoltoCallDetail* detail;
@property (nonatomic, strong) NSArray<NSString*>* detailTabTitles;
@property (nonatomic, strong) NSString* summaryMessage;
@property (nonatomic, strong) NSTask* summaryTask;
@property (nonatomic, assign) BOOL summaryRunning;
/* Playback of the open call's kept audio (Transcript tab only). */
@property (nonatomic, strong) AscoltoCallPlayer* player;
@property (nonatomic, assign) int64_t playerSessionID;
@property (nonatomic, strong) AscoltoAudioBar* audioBar;
@property (nonatomic, strong) NSArray<AscoltoTurnView*>* turnViews;
@property (nonatomic, strong) NSScrollView* transcriptScroll;
@property (nonatomic, strong) AscoltoButton* backToPoint;
/* The list follows playback until the user scrolls away from it. */
@property (nonatomic, assign) BOOL following;
@property (nonatomic, assign) NSInteger currentTurn;
@property (nonatomic, assign) BOOL adjustingScroll;
/* 0 Originale, 1 Entrambi, 2 Italiano; only a translated call shows it. */
@property (nonatomic, assign) NSInteger translationMode;
@property (nonatomic, strong) AscoltoTranscriptSelector* translationSelector;
/* Transcript version the user picked for the open call; 0 shows the newest. */
@property (nonatomic, assign) int64_t shownVersion;
/* Inline speaker rename over the transcript: the clicked name and its editor. */
@property (nonatomic, strong) NSView* speakerEditor;
@property (nonatomic, strong) NSTextField* speakerField;
@property (nonatomic, copy) NSString* speakerLabel;
@property (nonatomic, copy) NSString* speakerChannel;
/* The title is edited in place: Return saves, Escape restores the previous one. */
@property (nonatomic, assign) BOOL renaming;
@property (nonatomic, strong) NSTextField* titleField;
/* Confirmation veil over the whole window while a call is about to be deleted. */
@property (nonatomic, strong) NSView* deleteOverlay;
/* The calls the open confirmation deletes: the open call, a list card's, or
 * the multiple selection. */
@property (nonatomic, strong) AscoltoCallRecord* deleteTarget;
@property (nonatomic, copy) NSArray<AscoltoCallRecord*>* deleteTargets;
/* Multiple selection on the list: entered by long press or Command-click. */
@property (nonatomic, strong) NSMutableOrderedSet<NSNumber*>* checkedSessions;
@property (nonatomic, strong) NSView* searchPill;
@property (nonatomic, strong) AscoltoFillView* selectionBar;
@property (nonatomic, strong) NSTextField* selectionCount;
@property (nonatomic, strong) NSButton* selectionDelete;
/* Quiet failure line under the header; never a modal error after an action. */
@property (nonatomic, copy) NSString* actionMessage;
/* The header's overflow menu confirms the copy beside its button, then fades. */
@property (nonatomic, strong) NSTimer* diagnosticsCopiedTimer;
@property (nonatomic, strong) NSDate* diagnosticsCopiedAt;
/* Model, precision and language choice for a local re-transcription. */
@property (nonatomic, strong) NSPanel* retranscriptionSheet;
@property (nonatomic, strong) NSPopUpButton* retranscriptionModels;
@property (nonatomic, strong) AscoltoPrecisionSelector* retranscriptionPrecision;
@property (nonatomic, strong) NSPopUpButton* retranscriptionLanguages;
@property (nonatomic, strong) AscoltoButton* retranscriptionConfirm;
@property (nonatomic, strong) NSTextField* retranscriptionPrecisionLabel;
@property (nonatomic, strong) NSTextField* retranscriptionLanguageLabel;
@property (nonatomic, assign) int64_t retranscriptionSession;
/* The cloud confirmation is bound to what it displayed: the session, the
   provider and the model are captured when it opens, so a selection changed in
   Settings cannot redirect the upload that the user approved. */
@property (nonatomic, assign) int64_t cloudSessionID;
@property (nonatomic, copy) NSString* cloudProviderCode;
@property (nonatomic, copy) NSString* cloudModelID;
@property (nonatomic, copy) void (^retranscriptionCompletion)(BOOL queued, NSString* message);
@property (nonatomic, assign) int64_t preparingTranscriptionSession;
@property (nonatomic, strong) AscoltoRetranscriptionPreparation* transcriptionPreparation;
@property (nonatomic, copy) NSString* transcriptionFailure;
@property (nonatomic, assign) int64_t transcriptionFailureSession;
/* The recording card polls the copied snapshot; it never reads the session. */
@property (nonatomic, strong) AscoltoRecordingCardView* recordingCard;
@property (nonatomic, assign) BOOL recordingLive;
/* The session the recording card shows, kept across the end of the call so its
 * open detail can reload with the final transcript. */
@property (nonatomic, assign) int64_t recordingCardSessionID;
@property (nonatomic, assign) BOOL stopConfirming;
/* Pause and stop in the header of the call being recorded, and the live text
 * they appear above. The text is re-rendered only when it changes. */
@property (nonatomic, strong) AscoltoHeaderRecordingButton* detailPause;
@property (nonatomic, strong) AscoltoHeaderRecordingButton* detailStop;
@property (nonatomic, strong) NSStackView* liveTranscriptStack;
@property (nonatomic, copy) NSString* liveTranscriptSignature;
/* Optional cloud retranscription of the open call: the confirmation over the
 * window, then the worker that uploads the saved audio. */
@property (nonatomic, strong) NSView* cloudOverlay;
@property (nonatomic, strong) NSTask* cloudTask;
/* The running cloud request belongs to one call; a controller-wide flag showed
   its progress on whichever call happened to be open. */
@property (nonatomic, assign) int64_t cloudRunningSession;
/* A message belongs to the call it was produced for. */
@property (nonatomic, assign) int64_t actionMessageSession;
/* Archive folder import from the Call list header. */
@property (nonatomic, strong) AscoltoButton* importButton;
@property (nonatomic, strong) NSProgressIndicator* importProgress;
@property (nonatomic, strong) NSTask* importTask;
@property (nonatomic, assign) BOOL importing;
@property (nonatomic, strong) NSPanel* importSummarySheet;
@end

@implementation AscoltoCallsViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _following = YES;
    _currentTurn = -1;
    _translationMode = 1;
    self.view = [[AscoltoCallsBackground alloc] initWithFrame:NSMakeRect(0, 0, 800, 700)];
    [self buildInterface];
    [self buildFormatters];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(callImagesChanged:)
                                               name:AscoltoCallImagesChangedNotification object:nil];
    [self installPasteMonitor];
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
    [self dismissDeleteConfirmation];
    [self dismissCloudConfirmation];
    [self dismissSpeakerEditor];
    self.recordingCard = nil;
    self.recordingLive = NO;
    self.recordingCardSessionID = 0;
    self.stopConfirming = NO;
    self.detailPause = nil;
    self.detailStop = nil;
    self.liveTranscriptSignature = nil;
    self.liveTranscriptStack = nil;
    self.renaming = NO;
    self.titleField = nil;
    [self stopPlayer];
    NSTask* task = self.summaryTask;
    self.summaryTask = nil;
    self.summaryRunning = NO;
    if (task.running) [task terminate];
    NSTask* cloud = self.cloudTask;
    self.cloudTask = nil;
    self.cloudRunningSession = 0;
    if (cloud.running) [cloud terminate];
    /* Closing the window ends an uncommitted audio preparation only: a job
     * already in the queue keeps running. */
    self.transcriptionPreparation.cancelled = YES;
    self.transcriptionPreparation = nil;
    self.preparingTranscriptionSession = 0;
    if (self.retranscriptionSheet) {
        [self.retranscriptionSheet.sheetParent endSheet:self.retranscriptionSheet];
        self.retranscriptionSheet = nil;
    }
    NSTask* importTask = self.importTask;
    self.importTask = nil;
    self.importing = NO;
    [self updateImportBusyState];
    if (importTask.running) [importTask terminate];
    if (self.importSummarySheet) {
        [self.importSummarySheet.sheetParent endSheet:self.importSummarySheet];
        self.importSummarySheet = nil;
    }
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
    [self updateImportBusyState];
}

/* The archive follows the post-call queue: a job that moves between queued,
 * running and finished changes the call it belongs to, and an open detail that
 * is never reloaded keeps saying "Queued" after completion. */
- (void)refreshQueueDrivenReload {
    NSDictionary* (^queue)(void) = self.snapshot ? self.snapshot()[@"localQueue"] : nil;
    NSDictionary* values = queue ? queue() : nil;
    if (![values isKindOfClass:NSDictionary.class]) return;
    NSString* signature = [NSString stringWithFormat:@"%@/%@/%@/%@", values[@"processing"], values[@"queued"],
        values[@"progress"], values[@"failed"]];
    if ([signature isEqualToString:self.queueSignature ?: @""]) return;
    self.queueSignature = signature;
    [self reload];
}

/* Compressing the audio leaves the transcription queue alone, so nothing else
 * says when it ends: while a listed call is still processing, the list is
 * read again every few seconds. */
- (void)refreshProcessingReload {
    BOOL processing = NO;
    for (AscoltoCallRecord* call in self.calls)
        if (call.processingStage.length) { processing = YES; break; }
    if (!processing || self.loading) return;
    NSDate* now = [NSDate date];
    if (self.processingReloadAt && [now timeIntervalSinceDate:self.processingReloadAt] < 3) return;
    self.processingReloadAt = now;
    [self reload];
}

- (void)refreshSetup {
    [self refreshRecordingCard];
    [self refreshQueueDrivenReload];
    [self refreshProcessingReload];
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

/* The card follows the session through the copied snapshot: it appears when a
 * recording starts, and the finished call returns to the archive list. The
 * header of the same call in its detail follows the same copied values. */
- (void)refreshRecordingCard {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSInteger state = [values[@"state"] integerValue];
    BOOL live = state == ASCOLTO_STATE_RECORDING || state == ASCOLTO_STATE_STOPPING;
    int64_t session = [values[@"recordingSessionID"] longLongValue];
    if (live && session > 0) self.recordingCardSessionID = session;
    if (live != self.recordingLive) {
        self.recordingLive = live;
        if (!live) self.stopConfirming = NO;
        [self renderList];
        if (!live) {
            /* The detail of the call that just ended shows its final transcript
             * and gets Delete back, without waiting for the archive reload. */
            AscoltoCallRecord* selected = self.selected;
            if (selected && self.recordingCardSessionID > 0 &&
                selected.sessionID == self.recordingCardSessionID) {
                self.liveTranscriptSignature = nil;
                [self renderDetail];
                [self loadDetailFor:selected];
            }
            self.recordingCardSessionID = 0;
        }
        /* The call that just ended becomes a normal archive row. */
        if (!live) [self reload];
        return;
    }
    if (state == ASCOLTO_STATE_STOPPING && self.stopConfirming) {
        self.stopConfirming = NO;
        [self.recordingCard setStopConfirming:NO];
        [self.detailStop setConfirming:NO];
    }
    [self refreshLiveTranscriptWithValues:values];
    [self updateDetailSessionControlsWithValues:values];
    [self.recordingCard updateWithValues:values];
}

- (void)recordingPausePressed {
    if (self.togglePause) self.togglePause();
}

- (void)recordingStopPressed {
    if (!self.stopConfirming) {
        self.stopConfirming = YES;
        [self.recordingCard setStopConfirming:YES];
        [self.detailStop setConfirming:YES];
        return;
    }
    self.stopConfirming = NO;
    [self.recordingCard setStopConfirming:NO];
    [self.detailStop setConfirming:NO];
    if (self.stopRecording) self.stopRecording();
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
    title.identifier = @"callsTitle";
    NSProgressIndicator* importProgress = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    importProgress.style = NSProgressIndicatorStyleSpinning;
    importProgress.controlSize = NSControlSizeSmall;
    importProgress.displayedWhenStopped = NO;
    importProgress.hidden = YES;
    importProgress.identifier = @"importFolderProgress";
    [importProgress.widthAnchor constraintEqualToConstant:16].active = YES;
    [importProgress.heightAnchor constraintEqualToConstant:16].active = YES;
    self.importProgress = importProgress;

    AscoltoButton* importButton = [AscoltoButton title:ASTR(@"Import folder…")
                                                 style:AscoltoButtonStylePlain
                                                target:self
                                                action:@selector(importFolderPressed:)];
    importButton.identifier = @"importFolder";
    importButton.layer.cornerRadius = 16;
    importButton.image = [AscoltoTheme symbolNamed:@"folder.badge.plus" pointSize:12 weight:NSFontWeightSemibold]
        ?: [AscoltoTheme symbolNamed:@"folder" pointSize:12 weight:NSFontWeightSemibold];
    importButton.imagePosition = NSImageLeading;
    importButton.imageHugsTitle = YES;
    importButton.imageScaling = NSImageScaleProportionallyDown;
    importButton.alignment = NSTextAlignmentCenter;
    importButton.toolTip = ASTR(@"Import folder…");
    importButton.accessibilityLabel = ASTR(@"Import folder…");
    [importButton.heightAnchor constraintEqualToConstant:32].active = YES;
    [importButton.widthAnchor constraintGreaterThanOrEqualToConstant:172].active = YES;
    self.importButton = importButton;

    NSView* headerSpacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [headerSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* headerRow = [NSStackView stackViewWithViews:@[title, headerSpacer, importProgress, importButton]];
    headerRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    headerRow.alignment = NSLayoutAttributeCenterY;
    headerRow.spacing = 10;
    headerRow.translatesAutoresizingMaskIntoConstraints = NO;
    [layout addArrangedSubview:headerRow];
    [headerRow.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [layout setCustomSpacing:18 afterView:headerRow];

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
    self.searchPill = searchPill;
    [self buildSelectionBarIn:layout];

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
        [self.detailContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [self.detailContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-28],
        [self.detailContainer.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:22],
        [self.detailContainer.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-22],
    ]];
    [self refreshSetup];
}

- (void)reload {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSString* config = values[@"configPath"];
    [self startSetupTimer];
    [self refreshSetup];
    if (!config.length) { [self renderCalls:@[]]; return; }
    /* Overlapping reloads each carry their own generation: the newest request
       wins even when an older answer arrives last, which a shared flag lost. */
    self.loading = YES;
    self.loadGeneration = self.loadGeneration + 1;
    NSUInteger generation = self.loadGeneration;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoLoadRecentCalls(config, 200, ^(NSArray<AscoltoCallRecord*>* calls) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.loadGeneration) return;
        strongSelf.loading = NO;
        [strongSelf renderCalls:calls];
    });
}

- (void)startSetupTimer {
    if (self.setupTimer) return;
    __weak AscoltoCallsViewController* weakSelf = self;
    self.setupTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* timer) {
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

- (void)openSession:(int64_t)sessionID {
    if (sessionID <= 0) return;
    for (AscoltoCallRecord* call in self.calls) {
        if (call.sessionID != sessionID) continue;
        self.pendingOpenSession = 0;
        [self selectCall:call];
        return;
    }
    self.pendingOpenSession = sessionID;
    [self reload];
}

- (void)renderCalls:(NSArray<AscoltoCallRecord*>*)calls {
    self.calls = calls;
    if (self.pendingOpenSession > 0) {
        int64_t pending = self.pendingOpenSession;
        self.pendingOpenSession = 0;
        for (AscoltoCallRecord* call in calls)
            if (call.sessionID == pending) { [self selectCall:call]; break; }
    }
    NSMutableArray<NSString*>* haystacks = [NSMutableArray arrayWithCapacity:calls.count];
    for (AscoltoCallRecord* call in calls) [haystacks addObject:[self haystackForRecord:call]];
    self.haystacks = haystacks;
    [self renderList];
    /* A reload after regeneration keeps the open detail on its fresh record. */
    if (!self.selected) return;
    for (AscoltoCallRecord* call in calls) {
        if (call.sessionID != self.selected.sessionID) continue;
        self.selected = call;
        /* A background reload never pulls the title out of an edit. */
        if (self.renaming) return;
        [self renderDetail];
        [self loadDetailFor:call];
        return;
    }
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
    self.recordingCard = nil;
    self.listPage.hidden = self.selected != nil;
    self.detailContainer.hidden = self.selected == nil;
    if (self.selected) return;

    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSInteger state = [values[@"state"] integerValue];
    BOOL live = state == ASCOLTO_STATE_RECORDING || state == ASCOLTO_STATE_STOPPING;
    int64_t liveSession = [values[@"recordingSessionID"] longLongValue];
    BOOL searching = self.search.stringValue.length > 0;
    NSMutableArray<AscoltoCallRecord*>* visible = [NSMutableArray array];
    for (AscoltoCallRecord* call in [self filtered]) {
        /* The recording card is this call while it runs, never a second row. */
        if (live && liveSession > 0 && call.sessionID == liveSession) continue;
        [visible addObject:call];
    }
    if (!visible.count && !live) {
        NSString* text = (self.calls.count || searching) ? ASTR(@"No call matches this search.")
                                                        : ASTR(@"No calls yet");
        NSTextField* empty = [AscoltoTheme label:text font:[AscoltoTheme mediumFontOfSize:15] color:AscoltoTheme.muted];
        empty.identifier = @"callListEmpty";
        [self.listStack addArrangedSubview:empty];
        [empty.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
        return;
    }
    NSString* previousGroup = nil;
    NSView* previousCard = nil;
    __weak AscoltoCallsViewController* weakSelf = self;
    /* The recording stays the first card, inside today's group, and it is not
     * filtered by the search. */
    if (live) {
        NSView* header = [self groupHeader:@"today" title:ASTR(@"Today")];
        [self.listStack addArrangedSubview:header];
        [header.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
        [self.listStack setCustomSpacing:5 afterView:header];
        AscoltoRecordingCardView* card = [[AscoltoRecordingCardView alloc] initWithValues:values];
        card.openPressed = ^{ [weakSelf openRecordingCall]; };
        card.pausePressed = ^{ [weakSelf recordingPausePressed]; };
        card.stopPressed = ^{ [weakSelf recordingStopPressed]; };
        [card setStopConfirming:self.stopConfirming];
        [self.listStack addArrangedSubview:card];
        [card.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
        [self.listStack setCustomSpacing:9 afterView:card];
        self.recordingCard = card;
        previousGroup = @"today";
        previousCard = card;
    }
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
        card.selection = ^(AscoltoCallRecord* record) {
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf) return;
            BOOL command = (NSEvent.modifierFlags & NSEventModifierFlagCommand) != 0;
            if (strongSelf.checkedSessions.count || command) [strongSelf toggleChecked:record];
            else [strongSelf selectCall:record];
        };
        card.contextMenu = ^NSMenu*(AscoltoCallRecord* record) {
            return [weakSelf contextMenuForCall:record];
        };
        card.longPressed = ^(AscoltoCallRecord* record) { [weakSelf toggleChecked:record]; };
        card.checked = [self.checkedSessions containsObject:@(call.sessionID)];
        [self.listStack addArrangedSubview:card];
        [card.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
        previousCard = card;
    }
    if (!visible.count && live && searching) {
        NSTextField* empty = [AscoltoTheme label:ASTR(@"No call matches this search.")
                                            font:[AscoltoTheme mediumFontOfSize:15] color:AscoltoTheme.muted];
        empty.identifier = @"callListEmpty";
        if (previousCard) [self.listStack setCustomSpacing:13 afterView:previousCard];
        [self.listStack addArrangedSubview:empty];
        [empty.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
    }
}

- (void)controlTextDidChange:(NSNotification*)notification {
    if (notification.object == self.titleField || notification.object == self.speakerField) return;
    [self renderList];
}

/* Return saves the title, Escape restores the previous one. The speaker field
 * follows the same keys inside its rename editor. */
- (BOOL)control:(NSControl*)control textView:(NSTextView*)textView doCommandBySelector:(SEL)command {
    (void)textView;
    if (control == self.speakerField) {
        if (command == @selector(insertNewline:)) { [self commitSpeakerRename]; return YES; }
        if (command == @selector(cancelOperation:)) { [self cancelSpeakerRename]; return YES; }
        return NO;
    }
    if (control != self.titleField) return NO;
    if (command == @selector(insertNewline:)) { [self commitRename]; return YES; }
    if (command == @selector(cancelOperation:)) { [self cancelRename]; return YES; }
    return NO;
}

- (void)focusSearch:(id)sender {
    (void)sender;
    [self.view.window makeFirstResponder:self.search];
}

- (void)openSettingsPressed:(id)sender {
    (void)sender;
    if (self.openSettings) self.openSettings();
}

- (NSView*)cardWithScroll:(void (^)(NSStackView* stack))build {
    return [self cardWithScrollInset:24 accessory:nil overlay:nil build:build];
}

/* A card whose content scrolls. An accessory (the audio bar) closes the card and
 * takes the scroll's bottom; an overlay ("back to the playing point") floats over
 * the scroll just above it. */
- (NSView*)cardWithScrollInset:(CGFloat)inset accessory:(NSView*)accessory overlay:(NSView*)overlay
                         build:(void (^)(NSStackView* stack))build {
    NSView* card = [AscoltoTheme cardView];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    AscoltoCallsDocument* document = [[AscoltoCallsDocument alloc] initWithFrame:NSMakeRect(0, 0, 400, 400)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    NSStackView* stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:document.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:document.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:document.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];
    [card addSubview:scroll];
    NSMutableArray<NSLayoutConstraint*>* constraints = [NSMutableArray arrayWithArray:@[
        [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:inset],
        [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-inset],
        [scroll.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
    ]];
    if (accessory) {
        [card addSubview:accessory];
        [constraints addObjectsFromArray:@[
            [accessory.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
            [accessory.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
            [accessory.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
            [accessory.heightAnchor constraintEqualToConstant:64],
            [scroll.bottomAnchor constraintEqualToAnchor:accessory.topAnchor],
        ]];
    } else {
        [constraints addObject:[scroll.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-22]];
    }
    if (overlay) {
        NSView* above = accessory ?: card;
        [card addSubview:overlay];
        [constraints addObjectsFromArray:@[
            [overlay.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
            [overlay.bottomAnchor constraintEqualToAnchor:above.topAnchor constant:-14],
        ]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    if (build) build(stack);
    return card;
}

- (NSTextField*)detailLabel:(NSString*)text toStack:(NSStackView*)stack font:(NSFont*)font color:(NSColor*)color {
    NSTextField* label = [AscoltoTheme label:text font:font color:color];
    label.maximumNumberOfLines = 0;
    [stack addArrangedSubview:label];
    [stack.widthAnchor constraintEqualToAnchor:label.widthAnchor].active = YES;
    return label;
}

/* Recap Markdown is written by the AI worker; the tab only translates the
 * section names and keeps the words, dropping timing citations from the
 * reading flow (the artifact keeps them). */
- (void)appendSummary:(NSString*)markdown toStack:(NSStackView*)stack after:(NSView*)previous {
    NSString* section = @"";
    BOOL hasContent = NO;
    NSArray<NSString*>* lines = [(markdown ?: @"") componentsSeparatedByString:@"\n"];
    for (NSString* raw in lines) {
        NSString* line = ascolto_trimmed(raw);
        if (!line.length || [line hasPrefix:@"Status:"]) continue;
        if ([line hasPrefix:@"##"]) {
            NSString* heading = ascolto_trimmed([line substringFromIndex:2]);
            section = ascolto_summary_section(heading);
            /* The card heading already says "Sintesi". */
            if ([section isEqual:@"summary"] && !hasContent) continue;
            NSTextField* label = [AscoltoTheme label:ascolto_summary_heading(heading) font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
            if (previous) [stack setCustomSpacing:hasContent ? 18 : 12 afterView:previous];
            [stack addArrangedSubview:label];
            [stack.widthAnchor constraintEqualToAnchor:label.widthAnchor].active = YES;
            previous = label;
            hasContent = YES;
            continue;
        }
        if ([line hasPrefix:@"# "]) continue;
        BOOL bullet = [line hasPrefix:@"- "] || [line hasPrefix:@"* "];
        NSString* text = ascolto_without_citations(bullet ? ascolto_trimmed([line substringFromIndex:2]) : line);
        if (!text.length) continue;
        if (bullet && [section isEqual:@"actions"]) {
            previous = [self appendAction:text toStack:stack after:previous];
        } else {
            NSString* copy = bullet ? [@"•  " stringByAppendingString:text] : text;
            if (previous) [stack setCustomSpacing:bullet ? 9 : 12 afterView:previous];
            NSTextField* label = [self detailLabel:copy toStack:stack font:[AscoltoTheme bodyFont] color:AscoltoTheme.ink];
            previous = label;
        }
        hasContent = YES;
    }
}

- (NSView*)appendAction:(NSString*)text toStack:(NSStackView*)stack after:(NSView*)previous {
    NSString* body = text;
    NSString* owner = nil;
    NSString* due = nil;
    NSRange ownerRange = [body rangeOfString:@" — Owner: "];
    if (ownerRange.location == NSNotFound) ownerRange = [body rangeOfString:@"— Owner: "];
    if (ownerRange.location != NSNotFound) {
        NSString* tail = ascolto_trimmed([body substringFromIndex:NSMaxRange(ownerRange)]);
        body = ascolto_trimmed([body substringToIndex:ownerRange.location]);
        NSRange dueRange = [tail rangeOfString:@"; due: "];
        if (dueRange.location != NSNotFound) {
            owner = ascolto_trimmed([tail substringToIndex:dueRange.location]);
            due = ascolto_trimmed([tail substringFromIndex:NSMaxRange(dueRange)]);
        } else {
            owner = tail;
        }
    }
    AscoltoFillView* row = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    row.fillColor = AscoltoTheme.subtle;
    row.cornerRadius = 10;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* what = [AscoltoTheme label:body font:[AscoltoTheme bodyFont] color:AscoltoTheme.ink];
    what.maximumNumberOfLines = 0;
    what.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:what];
    NSMutableArray<NSLayoutConstraint*>* constraints = [NSMutableArray arrayWithArray:@[
        [what.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:14],
        [what.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [what.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:8],
        [what.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-8],
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:40],
    ]];
    NSDictionary* captionAttributes = @{NSFontAttributeName: [AscoltoTheme captionFont]};
    CGFloat reserved = 28;
    if (owner.length) reserved += ceil([owner sizeWithAttributes:captionAttributes].width) + 14;
    if (due.length) reserved += ceil([due sizeWithAttributes:captionAttributes].width) + 14;
    [what.widthAnchor constraintEqualToAnchor:row.widthAnchor constant:-reserved].active = YES;
    NSTextField* when = nil;
    if (due.length) {
        when = [AscoltoTheme label:due font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        when.translatesAutoresizingMaskIntoConstraints = NO;
        when.alignment = NSTextAlignmentRight;
        [row addSubview:when];
        [constraints addObjectsFromArray:@[
            [when.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
            [when.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        ]];
    }
    NSTextField* who = nil;
    if (owner.length) {
        who = [AscoltoTheme label:owner font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        who.translatesAutoresizingMaskIntoConstraints = NO;
        who.alignment = NSTextAlignmentRight;
        [row addSubview:who];
        [constraints addObjectsFromArray:@[
            [who.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            when ? [who.trailingAnchor constraintEqualToAnchor:when.leadingAnchor constant:-14]
                 : [who.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
        ]];
    }
    NSView* rightmost = when ?: who;
    [constraints addObject:rightmost ? [what.trailingAnchor constraintLessThanOrEqualToAnchor:rightmost.leadingAnchor constant:-12]
                                     : [what.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-14]];
    [NSLayoutConstraint activateConstraints:constraints];
    if (previous) [stack setCustomSpacing:10 afterView:previous];
    [stack addArrangedSubview:row];
    [stack.widthAnchor constraintEqualToAnchor:row.widthAnchor].active = YES;
    return row;
}

- (NSView*)summaryTabFor:(AscoltoCallRecord*)call {
    __weak AscoltoCallsViewController* weakSelf = self;
    return [self cardWithScroll:^(NSStackView* stack) {
        AscoltoCallsViewController* owner = weakSelf;
        if (!owner) return;
        NSTextField* heading = [AscoltoTheme label:ASTR(@"Summary") font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
        [heading setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        [heading setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        AscoltoButton* regenerate = [AscoltoButton title:ASTR(@"Regenerate summary") style:AscoltoButtonStylePlain target:owner action:@selector(regenerateSummary:)];
        regenerate.identifier = @"regenerateSummary";
        regenerate.layer.cornerRadius = 16;
        regenerate.image = [AscoltoTheme symbolNamed:@"arrow.clockwise" pointSize:12 weight:NSFontWeightSemibold];
        regenerate.imagePosition = NSImageLeading;
        regenerate.imageHugsTitle = YES;
        regenerate.imageScaling = NSImageScaleProportionallyDown;
        regenerate.alignment = NSTextAlignmentCenter;
        regenerate.enabled = !owner.summaryRunning;
        [regenerate.heightAnchor constraintEqualToConstant:32].active = YES;
        [regenerate.widthAnchor constraintGreaterThanOrEqualToConstant:190].active = YES;
        NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
        [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView* headingRow = [NSStackView stackViewWithViews:@[heading, spacer, regenerate]];
        headingRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        headingRow.alignment = NSLayoutAttributeCenterY;
        headingRow.spacing = 12;
        [stack addArrangedSubview:headingRow];
        [stack.widthAnchor constraintEqualToAnchor:headingRow.widthAnchor].active = YES;
        NSView* previous = headingRow;
        if (owner.detail.recapStale && !owner.summaryRunning) {
            NSTextField* stale = [AscoltoTheme label:ASTR(@"The transcript was corrected after this summary.")
                                                font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
            stale.identifier = @"recapStale";
            [stack setCustomSpacing:8 afterView:previous];
            [stack addArrangedSubview:stale];
            previous = stale;
        }
        if (owner.summaryRunning) {
            NSProgressIndicator* progress = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 16, 16)];
            progress.style = NSProgressIndicatorStyleSpinning;
            progress.controlSize = NSControlSizeSmall;
            progress.indeterminate = YES;
            progress.identifier = @"recapProgress";
            [progress startAnimation:nil];
            NSTextField* label = [AscoltoTheme label:ASTR(@"Generating the summary…") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
            NSStackView* row = [NSStackView stackViewWithViews:@[progress, label]];
            row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
            row.alignment = NSLayoutAttributeCenterY;
            row.spacing = 8;
            [progress.widthAnchor constraintEqualToConstant:16].active = YES;
            [progress.heightAnchor constraintEqualToConstant:16].active = YES;
            [stack setCustomSpacing:14 afterView:previous];
            [stack addArrangedSubview:row];
            previous = row;
        }
        if (owner.summaryMessage.length) {
            [stack setCustomSpacing:14 afterView:previous];
            NSTextField* message = [owner detailLabel:owner.summaryMessage toStack:stack font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
            previous = message;
        }
        NSString* markdown = owner.detail.recapMarkdown ?: @"";
        if (!markdown.length) {
            [stack setCustomSpacing:14 afterView:previous];
            [owner detailLabel:ASTR(@"No summary for this call yet.") toStack:stack font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted];
            return;
        }
        [owner appendSummary:markdown toStack:stack after:previous];
    }];
}

- (NSView*)transcriptTabFor:(AscoltoCallRecord*)call {
    /* The call being recorded shows its live text, not the committed turns, and
     * has no saved audio to seek in. */
    if ([self isRecordingCall:call]) return [self liveTranscriptTab];
    NSArray<AscoltoCallTurn*>* turns = self.detail.turns ?: @[];
    NSDictionary<NSString*, NSNumber*>* slots = [self speakerSlotsForTurns:turns];
    NSMutableArray<AscoltoTurnView*>* rows = [NSMutableArray array];
    NSMutableArray<NSNumber*>* rowSlots = [NSMutableArray array];
    for (NSUInteger index = 0; index < turns.count; index++) {
        NSString* label = turns[index].speakerLabel ?: @"";
        NSInteger slot = slots[label] ? slots[label].integerValue : 0;
        [rows addObject:[self transcriptTurn:turns[index] slot:slot index:(NSInteger)index live:NO]];
        [rowSlots addObject:@(slot)];
    }
    self.turnViews = rows;

    /* Kept audio gets the bar and the player; without it the quiet note stands
     * alone, because the ticket that renders turns removes audio controls. */
    AscoltoCallPlayer* player = [self hasKeptAudio] ? [self playerForCall:call] : nil;
    self.currentTurn = player ? [self turnIndexAtPosition:player.position] : -1;
    AscoltoAudioBar* bar = player ? [[AscoltoAudioBar alloc] initWithPlayer:player turns:turns slots:rowSlots target:self] : nil;
    [bar refresh];
    self.audioBar = bar;
    if (bar) {
        AscoltoButton* back = [AscoltoButton title:[@"\u2191 " stringByAppendingString:ASTR(@"Back to the playing point")]
                                             style:AscoltoButtonStylePrimary target:self action:@selector(backToPlayingPoint:)];
        back.identifier = @"transcriptBack";
        back.accessibilityLabel = ASTR(@"Back to the playing point");
        back.layer.cornerRadius = 16;
        back.translatesAutoresizingMaskIntoConstraints = NO;
        back.hidden = YES;
        [back.heightAnchor constraintEqualToConstant:32].active = YES;
        [back.widthAnchor constraintGreaterThanOrEqualToConstant:210].active = YES;
        self.backToPoint = back;
    }

    NSView* card = [self cardWithScrollInset:(bar ? 12 : 24) accessory:bar overlay:self.backToPoint
                                       build:^(NSStackView* stack) {
        NSView* previous = [self transcriptHeader];
        if (previous) {
            [stack addArrangedSubview:previous];
            [stack.widthAnchor constraintEqualToAnchor:previous.widthAnchor].active = YES;
            NSView* rule = [AscoltoTheme ruleView];
            rule.translatesAutoresizingMaskIntoConstraints = NO;
            rule.identifier = @"transcriptHeaderRule";
            [stack setCustomSpacing:12 afterView:previous];
            [stack addArrangedSubview:rule];
            [stack.widthAnchor constraintEqualToAnchor:rule.widthAnchor].active = YES;
            [rule.heightAnchor constraintEqualToConstant:1].active = YES;
            previous = rule;
        }
        self.transcriptStack = stack;
        /* Images sit between the turns at their offset, like chat messages. */
        NSUInteger nextImage = 0;
        if (turns.count) {
            for (NSUInteger index = 0; index < rows.count; index++) {
                AscoltoTurnView* row = rows[index];
                previous = [self appendImagesUpTo:row.startMS from:&nextImage toStack:stack after:previous editable:YES];
                /* The board puts the first turn close under the header rule. */
                if (previous) [stack setCustomSpacing:index ? 6 : 10 afterView:previous];
                [stack addArrangedSubview:row];
                [stack.widthAnchor constraintEqualToAnchor:row.widthAnchor].active = YES;
                previous = row;
            }
        } else {
            /* Imported archives without committed rows still show their Markdown. */
            NSString* text = self.detail.transcriptMarkdown ?: @"";
            if (!text.length) text = ASTR(@"No transcript for this call yet.");
            if (previous) [stack setCustomSpacing:18 afterView:previous];
            previous = [self detailLabel:text toStack:stack font:[AscoltoTheme bodyFont] color:AscoltoTheme.ink];
        }
        previous = [self appendImagesUpTo:INT64_MAX from:&nextImage toStack:stack after:previous editable:YES];
        [self appendCloudTranscriptToStack:stack after:previous];
    }];
    card.identifier = @"transcriptTab";
    for (NSView* view in card.subviews)
        if ([view isKindOfClass:NSScrollView.class]) self.transcriptScroll = (NSScrollView*)view;
    if (self.transcriptScroll) {
        NSClipView* clip = self.transcriptScroll.contentView;
        clip.postsBoundsChangedNotifications = YES;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(transcriptClipChanged:)
                                                   name:NSViewBoundsDidChangeNotification object:clip];
        [self acceptImageDropsIn:self.transcriptScroll];
    }
    [self highlightCurrentTurn];
    return card;
}

/* The transcript of the call being recorded: the same copied live text the
 * floating panel reads, mapped to the committed turn row, without audio, cloud
 * or speaker-rename controls. It updates in place as the text changes. */
- (NSView*)liveTranscriptTab {
    NSView* card = [self cardWithScrollInset:24 accessory:nil overlay:nil
                                       build:^(NSStackView* stack) {
        self.liveTranscriptStack = stack;
        [self appendLiveTranscriptToStack:stack];
    }];
    card.identifier = @"transcriptTab";
    for (NSView* view in card.subviews)
        if ([view isKindOfClass:NSScrollView.class]) self.transcriptScroll = (NSScrollView*)view;
    if (self.transcriptScroll) {
        NSClipView* clip = self.transcriptScroll.contentView;
        clip.postsBoundsChangedNotifications = YES;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(transcriptClipChanged:)
                                                   name:NSViewBoundsDidChangeNotification object:clip];
    }
    if (self.transcriptScroll) [self acceptImageDropsIn:self.transcriptScroll];
    self.liveTranscriptSignature = [self liveTranscriptSignatureFor:[self liveTurnsFromSnapshot]];
    return card;
}

- (NSArray<AscoltoLiveTurn*>*)liveTurnsFromValues:(NSDictionary*)values {
    NSArray<AscoltoLiveTurn*>* turns = values[@"liveTurns"];
    return [turns isKindOfClass:NSArray.class] ? turns : @[];
}

- (NSArray<AscoltoLiveTurn*>*)liveTurnsFromSnapshot {
    return [self liveTurnsFromValues:self.snapshot ? self.snapshot() : nil];
}

/* A turn corrected in place keeps its ID, so the identity covers the text of
 * every turn: a changed phrase redraws the rows, an unchanged one does not. */
- (NSString*)liveTranscriptSignatureFor:(NSArray<AscoltoLiveTurn*>*)liveTurns {
    NSMutableString* signature = [NSMutableString stringWithFormat:@"images:%lu\n", (unsigned long)self.detail.images.count];
    for (AscoltoLiveTurn* turn in liveTurns)
        [signature appendFormat:@"%ld:%lu|%d:%d|%@|%@\n", (long)turn.channel,
                                   (unsigned long)turn.ordinal, turn.refined, turn.settled,
                                   turn.original ?: @"", turn.translation ?: @""];
    return signature;
}

/* Live turns carry no end time in the row; it only needs the speaker, the
 * time, the original and the optional translation. */
- (NSArray<AscoltoCallTurn*>*)liveTranscriptTurns {
    NSMutableArray<AscoltoCallTurn*>* turns = [NSMutableArray array];
    for (AscoltoLiveTurn* live in [self liveTurnsFromSnapshot]) {
        if (!live.original.length) continue;
        AscoltoCallTurn* turn = [AscoltoCallTurn new];
        turn.speakerLabel = live.speaker.length ? live.speaker : ASTR(@"Others");
        turn.startMS = ascolto_live_turn_ms(live.time);
        turn.endMS = turn.startMS;
        turn.text = live.original;
        turn.translation = live.translation;
        turn.draft = !live.refined && !live.settled;
        [turns addObject:turn];
    }
    return turns;
}

/* No live turn yet: the tab says so quietly instead of showing an empty card. */
- (void)appendLiveTranscriptToStack:(NSStackView*)stack {
    NSArray<AscoltoCallTurn*>* turns = [self liveTranscriptTurns];
    if (!turns.count) {
        NSTextField* note = [self detailLabel:ASTR(@"The live transcript appears here as people speak.")
                                        toStack:stack font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted];
        note.identifier = @"liveTranscriptNote";
        self.transcriptStack = stack;
        NSUInteger nextImage = 0;
        [self appendImagesUpTo:INT64_MAX from:&nextImage toStack:stack after:note editable:YES];
        return;
    }
    NSDictionary<NSString*, NSNumber*>* slots = [self speakerSlotsForTurns:turns];
    NSView* previous = nil;
    NSUInteger nextImage = 0;
    self.transcriptStack = stack;
    for (NSUInteger index = 0; index < turns.count; index++) {
        NSString* label = turns[index].speakerLabel ?: @"";
        NSInteger slot = slots[label] ? slots[label].integerValue : 0;
        AscoltoTurnView* row = [self transcriptTurn:turns[index] slot:slot index:(NSInteger)index live:YES];
        row.identifier = [NSString stringWithFormat:@"liveTurnRow:%lu", (unsigned long)index];
        previous = [self appendImagesUpTo:turns[index].startMS from:&nextImage toStack:stack after:previous editable:YES];
        if (previous) [stack setCustomSpacing:index ? 6 : 10 afterView:previous];
        [stack addArrangedSubview:row];
        [stack.widthAnchor constraintEqualToAnchor:row.widthAnchor].active = YES;
        previous = row;
    }
    [self appendImagesUpTo:INT64_MAX from:&nextImage toStack:stack after:previous editable:YES];
}

/* Only changed live turns redraw the rows: the header and its actions stay. */
- (void)refreshLiveTranscriptWithValues:(NSDictionary*)values {
    if (self.detailTab != 1 || !self.liveTranscriptStack) return;
    if (!self.selected || ![self isRecordingCall:self.selected]) return;
    NSString* signature = [self liveTranscriptSignatureFor:[self liveTurnsFromValues:values]];
    if ([signature isEqualToString:self.liveTranscriptSignature ?: @""]) return;
    self.liveTranscriptSignature = signature;
    NSStackView* stack = self.liveTranscriptStack;
    for (NSView* view in stack.arrangedSubviews.copy) {
        [stack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    [self appendLiveTranscriptToStack:stack];
    if (self.following) [self scrollToLiveNewest];
}

/* The newest turn is the last line of the live transcript; a user who scrolled
 * up keeps their place until they come back to it. */
- (void)scrollToLiveNewest {
    NSScrollView* scroll = self.transcriptScroll;
    NSView* document = scroll.documentView;
    if (!scroll || !document) return;
    [document layoutSubtreeIfNeeded];
    CGFloat maximum = MAX(0, NSHeight(document.frame) - NSHeight(scroll.contentView.bounds));
    self.adjustingScroll = YES;
    [scroll.contentView scrollToPoint:NSMakePoint(0, maximum)];
    [scroll reflectScrolledClipView:scroll.contentView];
    self.adjustingScroll = NO;
}

/* The tab's own row: the language selector for a translated call, the cloud
 * action when it is configured, and the quiet note when no audio was kept. A
 * rule closes it, as the board draws it. */
- (NSView*)transcriptHeader {
    BOOL translated = self.detail.translated && self.detail.turns.count;
    BOOL noAudio = ![self hasKeptAudio];
    BOOL cloud = [self cloudTranscriptionOffered];
    NSPopUpButton* versions = [self transcriptVersionMenu];
    if (!versions && !translated && !noAudio && !cloud && !self.cloudTaskRunning) return nil;
    NSView* row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.identifier = @"transcriptHeader";
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableArray<NSLayoutConstraint*>* constraints = [NSMutableArray array];
    /* Leading controls: the version menu, then the language selector. The
     * last one of them is what the trailing control keeps its distance from. */
    NSView* selector = nil;
    if (versions) {
        [row addSubview:versions];
        [constraints addObjectsFromArray:@[
            [versions.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [versions.topAnchor constraintEqualToAnchor:row.topAnchor],
            [versions.heightAnchor constraintEqualToConstant:32],
            [versions.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        ]];
        selector = versions;
    }
    if (translated) {
        AscoltoTranscriptSelector* modes = [[AscoltoTranscriptSelector alloc] initWithMode:self.translationMode
                                                                                    target:self action:@selector(changeTranslationMode:)];
        self.translationSelector = modes;
        [row addSubview:modes];
        [constraints addObjectsFromArray:@[
            versions ? [modes.leadingAnchor constraintEqualToAnchor:versions.trailingAnchor constant:12]
                     : [modes.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [modes.heightAnchor constraintEqualToConstant:32],
        ]];
        if (versions) {
            [constraints addObject:[modes.centerYAnchor constraintEqualToAnchor:versions.centerYAnchor]];
        } else {
            [constraints addObjectsFromArray:@[
                [modes.topAnchor constraintEqualToAnchor:row.topAnchor],
                [modes.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
            ]];
        }
        selector = modes;
    }
    /* One trailing control: the cloud action, its own progress, or the note of
     * a call whose audio was not kept. */
    NSView* trailing = nil;
    if (self.cloudTaskRunning) {
        NSTextField* status = [AscoltoTheme label:ASTR(@"Cloud transcription in progress…") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        status.identifier = @"cloudStatus";
        status.alignment = NSTextAlignmentRight;
        status.translatesAutoresizingMaskIntoConstraints = NO;
        trailing = status;
    } else if (cloud) {
        trailing = [self cloudTranscriptionButton];
    } else if (noAudio) {
        NSTextField* status = [AscoltoTheme label:ASTR(@"Audio not kept") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        status.identifier = @"transcriptAudioStatus";
        status.alignment = NSTextAlignmentRight;
        status.translatesAutoresizingMaskIntoConstraints = NO;
        trailing = status;
    }
    if (trailing) {
        [row addSubview:trailing];
        [constraints addObjectsFromArray:@[
            [trailing.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [trailing.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            selector ? [trailing.leadingAnchor constraintGreaterThanOrEqualToAnchor:selector.trailingAnchor constant:12]
                     : [trailing.leadingAnchor constraintGreaterThanOrEqualToAnchor:row.leadingAnchor],
        ]];
        if (!selector) {
            [constraints addObjectsFromArray:@[
                [trailing.topAnchor constraintEqualToAnchor:row.topAnchor],
                [trailing.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
            ]];
        }
    }
    [NSLayoutConstraint activateConstraints:constraints];
    return row;
}

/* A call retranscribed on this Mac lists its transcripts, newest last; the
 * shown one is selected. A call with only its first transcript has no menu. */
- (NSPopUpButton*)transcriptVersionMenu {
    NSArray<AscoltoTranscriptVersion*>* versions = self.detail.versions ?: @[];
    if (versions.count < 2) return nil;
    NSPopUpButton* menu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    menu.identifier = @"transcriptVersion";
    menu.accessibilityLabel = ASTR(@"Transcript version");
    menu.toolTip = ASTR(@"Transcript version");
    menu.translatesAutoresizingMaskIntoConstraints = NO;
    menu.target = self;
    menu.action = @selector(changeTranscriptVersion:);
    for (AscoltoTranscriptVersion* version in versions) {
        NSString* model = [self transcriptionModelName:version.modelID];
        NSString* title = version.original
            ? (model.length ? [NSString stringWithFormat:@"%@ · %@", ASTR(@"First transcription"), model] : ASTR(@"First transcription"))
            : [NSString stringWithFormat:@"%@ · %@", model.length ? model : ASTR(@"Retranscription"),
                                         version.created ? [self dayAndTime:version.created] : @""];
        /* The menu itself keeps repeated titles (the same model run twice),
         * which the pop-up's own add method would merge. */
        NSMenuItem* item = [menu.menu addItemWithTitle:title action:NULL keyEquivalent:@""];
        item.representedObject = @(version.sessionID);
        if (version.sessionID == self.detail.shownSessionID) [menu selectItem:item];
    }
    return menu;
}

- (void)changeTranscriptVersion:(NSPopUpButton*)sender {
    NSNumber* session = sender.selectedItem.representedObject;
    AscoltoCallRecord* call = self.selected;
    if (![session isKindOfClass:NSNumber.class] || !call) return;
    if (session.longLongValue == self.detail.shownSessionID) return;
    self.shownVersion = session.longLongValue;
    [self dismissSpeakerEditor];
    [self loadDetailFor:call];
}

/* Offered only for a finished call with kept audio while cloud transcription is
 * enabled, and never twice at once. */
- (void)clearActionMessage {
    self.actionMessage = nil;
    self.actionMessageSession = 0;
}

/* A cloud request in flight belongs to one call only. */
- (BOOL)cloudRunningFor:(AscoltoCallRecord*)call {
    return call && self.cloudRunningSession == call.sessionID;
}

- (BOOL)cloudTaskRunning {
    return self.cloudRunningSession != 0;
}

/* The message shown for one call: another call's error never appears on it. */
- (NSString*)messageFor:(AscoltoCallRecord*)call {
    if (!self.actionMessage.length) return nil;
    if (!call || self.actionMessageSession == 0) return self.actionMessage;
    return self.actionMessageSession == call.sessionID ? self.actionMessage : nil;
}

- (BOOL)cloudTranscriptionOffered {
    if (!self.selected || [self cloudRunningFor:self.selected]) return NO;
    if (!self.detail.cloudTranscriptionAllowed || !self.detail.cloudTranscriptionProvider.length ||
        !self.detail.cloudTranscriptionModelID.length) return NO;
    if (![@[@"completed", @"failed"] containsObject:self.selected.machineState ?: @""]) return NO;
    if ([self isRecordingCall:self.selected]) return NO;
    /* The worker needs a ready transcript and a stereo or dual-channel archive:
       one readable file is enough to listen to, not to upload. */
    return self.detail.uploadInputsAvailable;
}

/* The board's capsule: the cloud symbol with its words, on the right of the
 * transcript header. */
- (NSView*)cloudTranscriptionButton {
    NSString* title = ASTR(@"Retranscribe in the cloud");
    AscoltoButton* button = [AscoltoButton title:title style:AscoltoButtonStylePlain
                                          target:self action:@selector(confirmCloudRetranscription:)];
    button.identifier = @"cloudRetranscribe";
    button.toolTip = title;
    button.accessibilityLabel = title;
    button.image = [AscoltoTheme symbolNamed:@"icloud.and.arrow.up" pointSize:13 weight:NSFontWeightMedium]
        ?: [AscoltoTheme symbolNamed:@"cloud" pointSize:13 weight:NSFontWeightMedium];
    button.imagePosition = NSImageLeading;
    button.imageScaling = NSImageScaleProportionallyDown;
    button.contentTintColor = AscoltoTheme.ink;
    button.layer.cornerRadius = 16;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    CGFloat text = ceil([title sizeWithAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium]}].width);
    [NSLayoutConstraint activateConstraints:@[
        [button.heightAnchor constraintEqualToConstant:32],
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:text + 46],
    ]];
    return button;
}

/* A completed cloud transcription is a second reading of this same call: it
 * sits under the canonical turns, named by the model that produced it, and the
 * local transcript stays where it was. */
- (void)appendCloudTranscriptToStack:(NSStackView*)stack after:(NSView*)previous {
    NSArray<AscoltoCallTurn*>* turns = self.detail.cloudTurns ?: @[];
    if (!turns.count) return;
    NSString* title = self.detail.cloudResultModel.length
        ? [NSString stringWithFormat:@"%@ · %@", ASTR(@"Cloud transcription"), self.detail.cloudResultModel]
        : ASTR(@"Cloud transcription");
    NSTextField* heading = [AscoltoTheme label:title font:[AscoltoTheme microFont] color:AscoltoTheme.muted];
    heading.identifier = @"cloudTranscriptHeading";
    if (previous) [stack setCustomSpacing:22 afterView:previous];
    [stack addArrangedSubview:heading];
    [stack.widthAnchor constraintEqualToAnchor:heading.widthAnchor].active = YES;
    previous = heading;
    NSDictionary<NSString*, NSNumber*>* slots = [self speakerSlotsForTurns:turns];
    for (NSUInteger index = 0; index < turns.count; index++) {
        AscoltoCallTurn* turn = turns[index];
        NSView* row = [self cloudTurnRow:turn slot:slots[turn.speakerLabel ?: @""].integerValue index:index];
        [stack setCustomSpacing:6 afterView:previous];
        [stack addArrangedSubview:row];
        [stack.widthAnchor constraintEqualToAnchor:row.widthAnchor].active = YES;
        previous = row;
    }
    /* The scroll view ends at the card's edge; keep a little air under the
     * last cloud turn. */
    NSView* air = [[NSView alloc] initWithFrame:NSZeroRect];
    air.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:air];
    [stack.widthAnchor constraintEqualToAnchor:air.widthAnchor].active = YES;
    [air.heightAnchor constraintEqualToConstant:8].active = YES;
}

/* One cloud turn: time, speaker and words, without the rename affordance of a
 * canonical turn because those names come from the provider's reading. */
- (NSView*)cloudTurnRow:(AscoltoCallTurn*)turn slot:(NSInteger)slot index:(NSUInteger)index {
    NSView* row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.identifier = [NSString stringWithFormat:@"cloudTurn:%lu", (unsigned long)index];
    NSString* name = AscoltoSpeakerName(turn.speakerLabel);
    row.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", name, ascolto_turn_time(turn.startMS)];
    NSTextField* time = [AscoltoTheme label:ascolto_turn_time(turn.startMS)
                                      font:[NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular]
                                     color:AscoltoTheme.muted];
    time.translatesAutoresizingMaskIntoConstraints = NO;
    [time setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [time setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSTextField* speaker = [AscoltoTheme label:name font:[AscoltoTheme semiboldFontOfSize:12.5]
                                        color:[AscoltoTheme speakerInk:slot]];
    speaker.translatesAutoresizingMaskIntoConstraints = NO;
    [speaker setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSTextField* body = [AscoltoTheme label:turn.text font:[AscoltoTheme bodyFont] color:AscoltoTheme.ink];
    body.maximumNumberOfLines = 0;
    body.selectable = YES;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView* view in @[time, speaker, body]) [row addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [time.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:13],
        [time.topAnchor constraintEqualToAnchor:row.topAnchor constant:4],
        [speaker.leadingAnchor constraintEqualToAnchor:time.trailingAnchor constant:8],
        [speaker.centerYAnchor constraintEqualToAnchor:time.centerYAnchor],
        [speaker.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-14],
        [body.leadingAnchor constraintEqualToAnchor:speaker.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
        [body.topAnchor constraintEqualToAnchor:time.bottomAnchor constant:1],
        [body.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-2],
    ]];
    return row;
}

/* Switching the reading view rebuilds the tab; playback keeps its own state. */
- (void)changeTranslationMode:(NSButton*)sender {
    if (!sender || sender.tag < 0 || sender.tag > 2) return;
    if (self.translationMode == sender.tag) return;
    self.translationMode = sender.tag;
    [self renderDetail];
}

/* One colour per speaker, shared with the Dettagli column: a speaker's slot is
 * its place in the call's speaker list, and any label outside that list keeps
 * its own slot instead of borrowing someone else's colour. */
- (NSDictionary<NSString*, NSNumber*>*)speakerSlotsForTurns:(NSArray<AscoltoCallTurn*>*)turns {
    NSMutableDictionary<NSString*, NSNumber*>* slots = [NSMutableDictionary dictionary];
    NSArray<NSString*>* labels = self.detail.speakerLabels ?: @[];
    for (NSUInteger index = 0; index < labels.count; index++) slots[labels[index]] = @(index);
    for (AscoltoCallTurn* turn in turns) {
        NSString* label = turn.speakerLabel ?: @"";
        if (!slots[label]) slots[label] = @(slots.count);
    }
    return slots;
}

/* The speaker name is the rename affordance: plain text, but a real button so
 * a click opens the editor instead of seeking the turn. */
- (NSButton*)speakerButtonForTurn:(AscoltoCallTurn*)turn index:(NSInteger)index name:(NSString*)name {
    NSButton* speaker = [NSButton buttonWithTitle:name target:self action:@selector(beginSpeakerRename:)];
    speaker.tag = index;
    speaker.bordered = NO;
    speaker.focusRingType = NSFocusRingTypeNone;
    speaker.identifier = [@"turnSpeaker:" stringByAppendingString:turn.speakerLabel ?: @""];
    speaker.toolTip = ASTR(@"Rename");
    speaker.accessibilityLabel = name;
    speaker.accessibilityHelp = ASTR(@"Rename speaker");
    speaker.attributedTitle = [[NSAttributedString alloc] initWithString:name attributes:@{
        NSFontAttributeName: [AscoltoTheme semiboldFontOfSize:13],
        NSForegroundColorAttributeName: AscoltoTheme.ink,
    }];
    speaker.translatesAutoresizingMaskIntoConstraints = NO;
    return speaker;
}

/* A participant in the Details column opens the same editor as the
 * transcript's speaker name: the stored speaker exists once the post-call
 * transcription has created it, so the name can be fixed without first
 * finding one of the person's turns. */
- (NSButton*)participantButtonForLabel:(NSString*)label index:(NSInteger)index name:(NSString*)name {
    NSButton* button = [NSButton buttonWithTitle:name target:self action:@selector(beginParticipantRename:)];
    button.tag = index;
    button.bordered = NO;
    button.focusRingType = NSFocusRingTypeNone;
    button.identifier = [@"participantSpeaker:" stringByAppendingString:label ?: @""];
    button.toolTip = ASTR(@"Rename");
    button.accessibilityLabel = name;
    button.accessibilityHelp = ASTR(@"Rename speaker");
    button.attributedTitle = [[NSAttributedString alloc] initWithString:name attributes:@{
        NSFontAttributeName: [AscoltoTheme mediumFontOfSize:13],
        NSForegroundColorAttributeName: AscoltoTheme.ink,
    }];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

/* A turn: avatar, name and time on one line, the words underneath. The row owns
 * a little padding so the playing turn's fill has room, and a click seeks. Two
 * languages add the translation under the original; a single-language view stays
 * one line, so it is compact. */
- (AscoltoTurnView*)transcriptTurn:(AscoltoCallTurn*)turn slot:(NSInteger)slot index:(NSInteger)index live:(BOOL)live {
    AscoltoTurnView* row = [[AscoltoTurnView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.turnIndex = index;
    row.startMS = turn.startMS;
    row.cornerRadius = 10;
    row.identifier = [NSString stringWithFormat:@"turnRow:%ld", (long)index];
    NSString* name = AscoltoSpeakerName(turn.speakerLabel);
    row.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", name, ascolto_turn_time(turn.startMS)];
    AscoltoFillView* accent = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    accent.fillColor = AscoltoTheme.accent;
    accent.cornerRadius = 1.5;
    accent.hidden = YES;
    accent.translatesAutoresizingMaskIntoConstraints = NO;
    row.accentBar = accent;
    [row addSubview:accent];
    NSView* avatar = [self avatarForName:name index:slot];
    avatar.identifier = [@"turnAvatar:" stringByAppendingString:turn.speakerLabel ?: @""];
    /* A live turn has no committed speaker row to rename: it stays plain text. */
    NSView* speaker = live
        ? [AscoltoTheme label:name font:[AscoltoTheme semiboldFontOfSize:13] color:AscoltoTheme.ink]
        : [self speakerButtonForTurn:turn index:index name:name];
    speaker.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* time = [AscoltoTheme label:ascolto_turn_time(turn.startMS)
                                      font:[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]
                                     color:AscoltoTheme.muted];
    time.translatesAutoresizingMaskIntoConstraints = NO;
    /* A corrected turn says so beside its time; hovering says who and when. */
    NSTextField* mark = nil;
    if (!live && turn.corrected) {
        mark = [AscoltoTheme label:ASTR(@"corrected") font:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium] color:AscoltoTheme.muted];
        mark.identifier = [NSString stringWithFormat:@"turnCorrected:%ld", (long)index];
        mark.toolTip = [self lastEditText:turn];
        mark.translatesAutoresizingMaskIntoConstraints = NO;
    }
    /* Italiano reads the translation; a turn the live translation never reached
     * keeps its original words instead of going blank. */
    NSString* translation = turn.translation;
    NSString* bodyText = turn.text;
    if (self.translationMode == 2 && translation.length) bodyText = translation;
    BOOL twoLanguages = self.translationMode == 1 && translation.length;
    /* The live source text of a draft is the accent; a translation shown in its
       place keeps the label colour. */
    BOOL sourceBody = !(self.translationMode == 2 && translation.length);
    NSColor* bodyColor = live && turn.draft && sourceBody ? NSColor.controlAccentColor : AscoltoTheme.ink;
    /* A translation of words corrected since reads dimmed, with the reason. */
    BOOL staleTranslation = turn.translationStale && translation.length;
    if (staleTranslation && !sourceBody) bodyColor = [AscoltoTheme.muted colorWithAlphaComponent:0.7];
    NSTextField* body = [AscoltoTheme label:bodyText font:[AscoltoTheme bodyFont] color:bodyColor];
    body.identifier = [NSString stringWithFormat:@"turnBody:%ld", (long)index];
    body.maximumNumberOfLines = 0;
    body.selectable = YES;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    if (staleTranslation && !sourceBody) body.toolTip = ASTR(@"Translated from the text before the correction");
    if (live) body.toolTip = ASTR(@"You can correct the transcript when the call ends");
    row.bodyField = body;
    for (NSView* view in @[avatar, speaker, time, body]) [row addSubview:view];
    if (mark) [row addSubview:mark];
    NSMutableArray<NSLayoutConstraint*>* constraints = [NSMutableArray arrayWithArray:@[
        [accent.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:1],
        [accent.topAnchor constraintEqualToAnchor:row.topAnchor constant:6],
        [accent.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-6],
        [accent.widthAnchor constraintEqualToConstant:3],
        [avatar.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:13],
        [avatar.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
        [speaker.leadingAnchor constraintEqualToAnchor:avatar.trailingAnchor constant:11],
        [speaker.centerYAnchor constraintEqualToAnchor:avatar.centerYAnchor],
        [time.leadingAnchor constraintEqualToAnchor:speaker.trailingAnchor constant:10],
        [time.centerYAnchor constraintEqualToAnchor:speaker.centerYAnchor],
        [(mark ?: time).trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-14],
        [body.leadingAnchor constraintEqualToAnchor:speaker.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
        [body.topAnchor constraintEqualToAnchor:avatar.bottomAnchor constant:4],
    ]];
    if (mark) {
        [constraints addObjectsFromArray:@[
            [mark.leadingAnchor constraintEqualToAnchor:time.trailingAnchor constant:8],
            [mark.centerYAnchor constraintEqualToAnchor:time.centerYAnchor],
        ]];
    }
    if (twoLanguages) {
        NSTextField* italian = [AscoltoTheme label:translation font:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular]
                                              color:staleTranslation ? [AscoltoTheme.muted colorWithAlphaComponent:0.55] : AscoltoTheme.muted];
        if (staleTranslation) italian.toolTip = ASTR(@"Translated from the text before the correction");
        italian.identifier = [NSString stringWithFormat:@"turnTranslation:%ld", (long)index];
        italian.maximumNumberOfLines = 0;
        italian.selectable = YES;
        italian.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:italian];
        [constraints addObjectsFromArray:@[
            [italian.leadingAnchor constraintEqualToAnchor:body.leadingAnchor],
            [italian.trailingAnchor constraintEqualToAnchor:body.trailingAnchor],
            [italian.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:3],
            [italian.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-10],
        ]];
    } else {
        [constraints addObject:[body.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-10]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    NSClickGestureRecognizer* click = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(turnClicked:)];
    click.delegate = self;
    [row addGestureRecognizer:click];
    if (!live && turn.utteranceID) {
        /* A double-click on the words corrects them; the single click waits
           for it, so editing never starts playback. */
        NSClickGestureRecognizer* twice = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(turnDoubleClicked:)];
        twice.numberOfClicksRequired = 2;
        twice.delegate = self;
        [row addGestureRecognizer:twice];
        __weak AscoltoCallsViewController* weakSelf = self;
        __weak AscoltoTurnView* weakRow = row;
        row.contextMenu = ^NSMenu* {
            AscoltoTurnView* strongRow = weakRow;
            return strongRow ? [weakSelf contextMenuForTurnRow:strongRow] : nil;
        };
    }
    return row;
}

- (NSView*)statusView:(NSString*)text tone:(AscoltoTone)tone {
    NSString* symbol = tone == AscoltoToneSuccess ? @"checkmark.circle.fill"
        : tone == AscoltoToneRequired ? @"exclamationmark.circle.fill" : @"circle.dashed";
    return [self statusView:text tone:tone symbol:symbol];
}

/* Status as icon plus words, never colour alone. An empty symbol is the quiet
 * running state the boards show as text only. */
- (NSView*)statusView:(NSString*)text tone:(AscoltoTone)tone symbol:(NSString*)symbol {
    NSView* container = [[NSView alloc] initWithFrame:NSZeroRect];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    NSImageView* icon = nil;
    if (symbol.length) {
        icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        icon.image = [AscoltoTheme symbolNamed:symbol pointSize:13 weight:NSFontWeightSemibold];
        icon.contentTintColor = [AscoltoTheme toneInk:tone];
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        [container addSubview:icon];
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
            [icon.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:15],
            [icon.heightAnchor constraintEqualToConstant:15],
        ]];
    }
    NSTextField* label = [AscoltoTheme label:text font:[AscoltoTheme mediumFontOfSize:13] color:[AscoltoTheme toneInk:tone]];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        icon ? [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:6]
             : [label.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [label.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [label.topAnchor constraintEqualToAnchor:container.topAnchor],
        [label.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
    ]];
    return container;
}

/* One operation: title and detail on the left, status on the right and, for
 * local re-transcription, its action under the detail like board 02. */
- (NSView*)activityRow:(NSString*)title detail:(NSString*)detail status:(NSString*)status
                  tone:(AscoltoTone)tone symbol:(NSString*)symbol
                action:(NSString*)actionTitle identifier:(NSString*)identifier target:(SEL)target {
    NSTextField* heading = [AscoltoTheme label:title font:[AscoltoTheme semiboldFontOfSize:15] color:AscoltoTheme.ink];
    NSTextField* subtitle = [AscoltoTheme label:detail ?: @"" font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    NSStackView* text = [NSStackView stackViewWithViews:@[heading, subtitle]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 3;
    text.translatesAutoresizingMaskIntoConstraints = NO;
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSView* badge = [self statusView:status tone:tone symbol:symbol];
    NSStackView* header = [NSStackView stackViewWithViews:@[text, spacer, badge]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.spacing = 12;
    header.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableArray<NSView*>* views = [NSMutableArray arrayWithObject:header];
    AscoltoButton* action = nil;
    if (actionTitle.length) {
        action = [AscoltoButton title:actionTitle style:AscoltoButtonStylePlain target:self action:target];
        action.identifier = identifier;
        action.toolTip = actionTitle;
        action.accessibilityLabel = actionTitle;
        action.translatesAutoresizingMaskIntoConstraints = NO;
        [action.heightAnchor constraintEqualToConstant:30].active = YES;
        [action.widthAnchor constraintGreaterThanOrEqualToConstant:84].active = YES;
        [views addObject:action];
    }
    NSStackView* row = [NSStackView stackViewWithViews:views];
    row.orientation = NSUserInterfaceLayoutOrientationVertical;
    row.alignment = NSLayoutAttributeLeading;
    row.spacing = action ? 10 : 0;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSView* container = [[NSView alloc] initWithFrame:NSZeroRect];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:row];
    NSMutableArray<NSLayoutConstraint*>* constraints = [NSMutableArray arrayWithArray:@[
        [row.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:container.topAnchor constant:12],
        [row.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-12],
        [header.widthAnchor constraintEqualToAnchor:row.widthAnchor],
    ]];
    [NSLayoutConstraint activateConstraints:constraints];
    return container;
}

- (NSString*)dayAndTime:(NSDate*)date {
    if (!date) return @"—";
    NSString* day = ascolto_day_text(date, self.mediumDateFormatter);
    return [NSString stringWithFormat:@"%@ %@", day, [self.shortTimeFormatter stringFromDate:date]];
}

- (NSString*)fileTime:(NSString*)path {
    NSDictionary* attributes = path.length ? [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL] : nil;
    NSDate* modified = attributes[NSFileModificationDate];
    if (!modified) return nil;
    return [self dayAndTime:modified];
}

/* The reason of a failed local version, in the interface language. The design
 * names the audio as not prepared; other recorded causes stay literal. */
- (NSString*)retranscriptionReasonForError:(NSString*)code state:(NSString*)state {
    if ([state isEqual:@"cancelled"])
        return ASTR(@"Transcription was cancelled. The previous transcript is preserved.");
    if ([code isEqual:@"model_unavailable"])
        return ASTR(@"The model is no longer available. The previous transcript is preserved.");
    if ([code isEqual:@"decode_failed"] || [code isEqual:@"source_audio_missing"] ||
        [code isEqual:@"audio_write_failed"] || [code isEqual:@"storage_error"])
        return ASTR(@"Audio not prepared. The previous transcript is preserved.");
    return ASTR(@"Transcription failed. The previous transcript is preserved.");
}

/* The "Trascrizione" row of board 02: saved transcript, the version being
 * prepared or queued, or the recorded failure with its way back. */
- (NSDictionary*)transcriptionRowFor:(AscoltoCallRecord*)call model:(NSString*)model {
    AscoltoCallDetail* detail = self.detail;
    BOOL exists = [self transcriptExistsFor:call];
    NSString* status = exists ? ASTR(@"Transcription completed") : ASTR(@"Unavailable");
    AscoltoTone tone = exists ? AscoltoToneSuccess : AscoltoToneNeutral;
    NSString* symbol = exists ? @"checkmark.circle.fill" : @"circle.dashed";
    NSString* subtitle = [self transcriptionDetailFor:call model:model] ?: @"";
    NSString* action = nil;
    BOOL preparing = self.preparingTranscriptionSession > 0 && self.preparingTranscriptionSession == call.sessionID;
    BOOL failedHere = self.transcriptionFailureSession > 0 && self.transcriptionFailureSession == call.sessionID && self.transcriptionFailure.length;
    NSString* state = detail.localTranscriptionState ?: @"";
    if (failedHere) {
        status = ASTR(@"Failed");
        tone = AscoltoToneRequired;
        symbol = @"exclamationmark.circle.fill";
        subtitle = self.transcriptionFailure;
        if (detail.canRetranscribe) action = ASTR(@"Retry");
    } else if (preparing) {
        status = ASTR(@"Preparing");
        tone = AscoltoToneNeutral;
        symbol = @"clock";
        subtitle = ASTR(@"Preparing the saved audio…");
    } else if ([state isEqual:@"queued"] || [state isEqual:@"running"]) {
        NSString* versionModel = [self transcriptionModelName:detail.localTranscriptionModelID] ?: model;
        subtitle = versionModel.length
            ? [NSString stringWithFormat:@"%@ · %@", versionModel, ASTR(@"the previous transcript stays")]
            : ASTR(@"the previous transcript stays");
        status = [state isEqual:@"queued"] ? ASTR(@"Queued") : ASTR(@"Running");
        tone = AscoltoToneNeutral;
        symbol = [state isEqual:@"queued"] ? @"clock" : @"";
    } else if ([state isEqual:@"failed"] || [state isEqual:@"cancelled"]) {
        status = ASTR(@"Failed");
        tone = AscoltoToneRequired;
        symbol = @"exclamationmark.circle.fill";
        subtitle = [self retranscriptionReasonForError:detail.localTranscriptionError state:state];
        if (detail.canRetranscribe) action = ASTR(@"Retry");
    } else if (detail.canRetranscribe) {
        action = ASTR(@"Retranscribe on this Mac");
    }
    NSMutableDictionary* row = [@{@"title": ASTR(@"Transcription"),
                                  @"detail": subtitle ?: @"",
                                  @"status": status,
                                  @"tone": @(tone),
                                  @"symbol": symbol ?: @""} mutableCopy];
    if (action.length) {
        row[@"action"] = action;
        row[@"identifier"] = @"retranscribeCall";
    }
    return row;
}

- (NSView*)activityTabFor:(AscoltoCallRecord*)call {
    AscoltoCallDetail* detail = self.detail;
    NSString* model = [self transcriptionModelName:detail.transcriptionModelID];
    return [self cardWithScroll:^(NSStackView* stack) {
        NSTextField* heading = [AscoltoTheme label:ASTR(@"What happened to this call") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        [stack addArrangedSubview:heading];
        [stack.widthAnchor constraintEqualToAnchor:heading.widthAnchor].active = YES;

        NSString* recordingDetail = call.started
            ? [NSString stringWithFormat:@"%@ – %@", [self dayAndTime:call.started], [self.shortTimeFormatter stringFromDate:call.ended ?: call.started]]
            : nil;
        BOOL live = [@[@"recording", @"paused", @"stopping"] containsObject:call.machineState ?: @""];
        NSMutableArray<NSDictionary*>* rows = [NSMutableArray arrayWithArray:@[
            @{@"title": ASTR(@"Recording"),
              @"detail": recordingDetail ?: @"",
              @"status": live ? ASTR(@"Running") : call.failed ? ASTR(@"Recording failed") : ASTR(@"Recording completed"),
              @"tone": @(live ? AscoltoToneNeutral : call.failed ? AscoltoToneRequired : AscoltoToneSuccess),
              @"symbol": live ? @"" : call.failed ? @"exclamationmark.circle.fill" : @"checkmark.circle.fill"},
            [self transcriptionRowFor:call model:model],
        ]];
        if (call.translationTurns > 0) {
            [rows addObject:@{@"title": ASTR(@"Live translation"),
                              @"detail": [NSString stringWithFormat:@"Apple Translation · %@",
                                          [NSString stringWithFormat:ASTR(@"%ld turns"), (long)call.translationTurns]],
                              @"status": ASTR(@"Live translation completed"),
                              @"tone": @(AscoltoToneSuccess),
                              @"symbol": @"checkmark.circle.fill"}];
        } else if (call.translationUnavailable > 0) {
            [rows addObject:@{@"title": ASTR(@"Live translation"),
                              @"detail": [NSString stringWithFormat:@"Apple Translation · %@",
                                          [NSString stringWithFormat:ASTR(@"%ld turns"), (long)call.translationUnavailable]],
                              @"status": ASTR(@"Translation unavailable"),
                              @"tone": @(AscoltoToneRequired),
                              @"symbol": @"exclamationmark.circle.fill"}];
        }
        NSString* summaryDetail = [self fileTime:call.recapPath] ?: @"";
        BOOL recap = ascolto_file_exists(call.recapPath);
        [rows addObject:@{@"title": ASTR(@"Recap"),
                          @"detail": summaryDetail,
                          @"status": recap ? ASTR(@"Summary completed") : ASTR(@"Not generated"),
                          @"tone": @(recap ? AscoltoToneSuccess : AscoltoToneNeutral),
                          @"symbol": recap ? @"checkmark.circle.fill" : @"circle.dashed"}];
        NSView* previous = heading;
        for (NSDictionary* row in rows) {
            NSView* rule = [AscoltoTheme ruleView];
            rule.translatesAutoresizingMaskIntoConstraints = NO;
            [stack setCustomSpacing:14 afterView:previous];
            [stack addArrangedSubview:rule];
            [stack.widthAnchor constraintEqualToAnchor:rule.widthAnchor].active = YES;
            [rule.heightAnchor constraintEqualToConstant:1].active = YES;
            NSView* content = [self activityRow:row[@"title"] detail:row[@"detail"] status:row[@"status"]
                                           tone:[row[@"tone"] integerValue] symbol:row[@"symbol"]
                                         action:row[@"action"] identifier:row[@"identifier"]
                                         target:@selector(retranscribeSelectedCall:)];
            [stack addArrangedSubview:content];
            [stack.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;
            previous = content;
        }
        [stack setCustomSpacing:18 afterView:previous];
        /* Diagnostics live in the header's menu, on every tab. */
    }];
}

- (BOOL)transcriptExistsFor:(AscoltoCallRecord*)call {
    return ascolto_file_exists(call.transcriptPath);
}

/* Kept audio is a saved archive on disk, not a database row: playback, skips
 * and the cloud action all depend on the file being there. */
- (BOOL)hasKeptAudio {
    return [self audioPath].length > 0;
}

/* The playable archive: both channel files played together (new calls), the
 * stereo M4A older calls kept, or whichever channel file exists (a single
 * channel is still something to hear). The readable set was resolved off the
 * main thread. */
- (NSArray<NSString*>*)audioPaths {
    NSDictionary<NSString*, NSString*>* artifacts = self.detail.readableArtifacts ?: @{};
    NSString* mic = artifacts[@"audio_mic_flac"];
    NSString* sys = artifacts[@"audio_sys_flac"];
    if (mic.length && sys.length) return @[mic, sys];
    for (NSString* kind in @[@"audio_m4a", @"audio_mic_flac", @"audio_sys_flac"])
        if (artifacts[kind].length) return @[artifacts[kind]];
    return @[];
}

- (NSString*)audioPath {
    return [self audioPaths].firstObject;
}

#pragma mark - Playback

/* A kept recording's length. The player replaces it with the decoded duration
 * when it has one; this covers the test output and undecodable files. */
- (NSTimeInterval)playbackDurationForCall:(AscoltoCallRecord*)call {
    if (call.started && call.ended) {
        NSTimeInterval seconds = [call.ended timeIntervalSinceDate:call.started];
        if (seconds > 0) return seconds;
    }
    int64_t lastMS = 0;
    for (AscoltoCallTurn* turn in self.detail.turns ?: @[]) lastMS = MAX(lastMS, turn.endMS);
    return lastMS / 1000.0;
}

/* One player per open call: switching tabs keeps the position, another call
 * starts from its own beginning. */
- (AscoltoCallPlayer*)playerForCall:(AscoltoCallRecord*)call {
    if (self.player && self.playerSessionID == call.sessionID) return self.player;
    [self.player stop];
    AscoltoCallPlayer* player = [[AscoltoCallPlayer alloc] initWithPaths:[self audioPaths]
                                                               duration:[self playbackDurationForCall:call]];
    __weak AscoltoCallsViewController* weakSelf = self;
    player.onTick = ^{ [weakSelf playerTicked]; };
    self.player = player;
    self.playerSessionID = call.sessionID;
    self.following = YES;
    self.currentTurn = -1;
    return player;
}

- (void)stopPlayer {
    [self.player stop];
    self.player = nil;
    self.playerSessionID = 0;
    self.following = YES;
    self.currentTurn = -1;
    [self highlightCurrentTurn];
}

/* The turn being played is the last one that already started, so the highlight
 * and the follow stay on a turn instead of flickering between them. Both
 * channels can start a turn on the same millisecond: the current turn keeps the
 * highlight while it still covers the position, and among turns that start
 * together the first in the list wins, so a click lands on the turn clicked. */
- (NSInteger)turnIndexAtPosition:(NSTimeInterval)seconds {
    NSArray<AscoltoCallTurn*>* turns = self.detail.turns ?: @[];
    NSInteger current = self.currentTurn;
    if (current >= 0 && current < (NSInteger)turns.count &&
        turns[current].startMS / 1000.0 <= seconds + 0.05 && seconds < turns[current].endMS / 1000.0)
        return current;
    NSInteger found = -1;
    for (NSInteger index = 0; index < (NSInteger)turns.count; index++)
        if (turns[index].startMS / 1000.0 <= seconds + 0.05 &&
            (found < 0 || turns[index].startMS != turns[found].startMS)) found = index;
    return found;
}

- (void)highlightCurrentTurn {
    for (NSUInteger index = 0; index < self.turnViews.count; index++)
        [self.turnViews[index] setCurrent:(NSInteger)index == self.currentTurn];
}

- (void)playerTicked {
    if (!self.player || !self.audioBar) return;
    if (self.player.failed) {
        /* A broken recording reports itself instead of advancing a clock. */
        [self.player stop];
        self.actionMessage = ASTR(@"The saved audio could not be played. The transcript is still readable.");
        [self renderDetail];
        return;
    }
    [self.audioBar refresh];
    NSInteger index = [self turnIndexAtPosition:self.player.position];
    if (index != self.currentTurn) {
        self.currentTurn = index;
        [self highlightCurrentTurn];
        if (self.following) [self scrollToTurn:index];
    }
    self.backToPoint.hidden = self.following || self.currentTurn < 0;
}

/* Keep the playing turn in the visible part of the list, without centring it
 * more than needed. Programmatic scrolling never counts as the user's. */
- (void)scrollToTurn:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.turnViews.count || !self.transcriptScroll) return;
    NSView* document = self.transcriptScroll.documentView;
    if (!document) return;
    NSView* row = self.turnViews[(NSUInteger)index];
    [document layoutSubtreeIfNeeded];
    NSRect target = [row convertRect:row.bounds toView:document];
    self.adjustingScroll = YES;
    [document scrollRectToVisible:NSInsetRect(target, 0, -16)];
    [self.transcriptScroll reflectScrolledClipView:self.transcriptScroll.contentView];
    self.adjustingScroll = NO;
}

- (void)togglePlayback:(id)sender {
    (void)sender;
    if (!self.player) return;
    [self.player toggle];
    if (self.player.playing) self.following = YES;
    [self playerTicked];
    if (self.player.playing) [self scrollToTurn:self.currentTurn];
}

- (void)skipBackward:(id)sender {
    (void)sender;
    [self.player skipBy:-10];
    [self playerTicked];
}

- (void)skipForward:(id)sender {
    (void)sender;
    [self.player skipBy:10];
    [self playerTicked];
}

- (void)cyclePlaybackSpeed:(id)sender {
    (void)sender;
    double rate = self.player.rate;
    self.player.rate = rate < 1.25 ? 1.5 : rate < 1.75 ? 2.0 : 1.0;
    [self playerTicked];
}

/* A button inside a turn (the speaker name) keeps its own click: the row's
 * recognizer would otherwise also fire on it, seek, play and close the editor
 * the button just opened. The words still seek. */
- (BOOL)gestureRecognizer:(NSGestureRecognizer*)recognizer shouldRequireFailureOfGestureRecognizer:(NSGestureRecognizer*)other {
    return [recognizer isKindOfClass:NSClickGestureRecognizer.class] && [other isKindOfClass:NSClickGestureRecognizer.class] &&
           ((NSClickGestureRecognizer*)recognizer).numberOfClicksRequired == 1 &&
           ((NSClickGestureRecognizer*)other).numberOfClicksRequired == 2 && recognizer.view == other.view;
}

- (BOOL)gestureRecognizer:(NSGestureRecognizer*)recognizer shouldAttemptToRecognizeWithEvent:(NSEvent*)event {
    NSView* row = recognizer.view;
    if (self.turnEditor && [self.turnEditor isDescendantOf:row]) return NO;
    if (![row isKindOfClass:AscoltoTurnView.class] || !row.superview) return YES;
    NSPoint point = [row.superview convertPoint:event.locationInWindow fromView:nil];
    for (NSView* hit = [row hitTest:point]; hit && hit != row; hit = hit.superview)
        if ([hit isKindOfClass:NSButton.class]) return NO;
    return YES;
}

/* Clicking a turn seeks there and plays it: the list follows the words the user
 * asked to hear. */
- (void)turnClicked:(NSClickGestureRecognizer*)gesture {
    if (![gesture.view isKindOfClass:AscoltoTurnView.class] || !self.player) return;
    AscoltoTurnView* row = (AscoltoTurnView*)gesture.view;
    [self dismissSpeakerEditor];
    [self.player seekTo:row.startMS / 1000.0];
    if (!self.player.playing) [self.player play];
    self.following = YES;
    self.currentTurn = row.turnIndex;
    [self highlightCurrentTurn];
    [self playerTicked];
    [self scrollToTurn:row.turnIndex];
}

- (void)backToPlayingPoint:(id)sender {
    (void)sender;
    self.following = YES;
    self.backToPoint.hidden = YES;
    [self scrollToTurn:self.currentTurn];
}

/* A scroll the list performs itself is guarded by adjustingScroll, so reaching
 * this point means the user moved the list away from the playing turn. A live
 * resize is the window, not the user reading elsewhere. */
- (void)transcriptClipChanged:(NSNotification*)notification {
    (void)notification;
    /* Filling the card for the first time is not a scroll, and a live resize
     * is the window, not the user reading elsewhere. */
    if (self.adjustingScroll || self.view.inLiveResize) return;
    /* The live transcript follows again once the reader is back at its end. */
    if (self.liveTranscriptStack) {
        NSScrollView* scroll = self.transcriptScroll;
        CGFloat bottom = NSHeight(scroll.documentView.frame) - NSHeight(scroll.contentView.bounds);
        self.following = NSMinY(scroll.contentView.bounds) >= bottom - 8;
        return;
    }
    self.following = NO;
    self.backToPoint.hidden = self.currentTurn < 0;
}

/* Leave the tab: drop the views and the observers, keep the position. */
- (void)teardownTranscript {
    if (self.transcriptScroll)
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSViewBoundsDidChangeNotification
                                                    object:self.transcriptScroll.contentView];
    self.transcriptScroll = nil;
    self.audioBar = nil;
    self.turnViews = nil;
    self.backToPoint = nil;
    self.translationSelector = nil;
    self.liveTranscriptStack = nil;
    self.currentTurn = -1;
}

- (NSString*)transcriptionDetailFor:(AscoltoCallRecord*)call model:(NSString*)model {
    NSString* time = [self fileTime:call.transcriptPath];
    NSMutableArray<NSString*>* parts = [NSMutableArray array];
    if (model.length) [parts addObject:[NSString stringWithFormat:@"%@ · %@", model, ASTR(@"on this Mac")]];
    if (time.length) [parts addObject:time];
    return [parts componentsJoinedByString:@" · "];
}

- (NSString*)transcriptionModelName:(NSString*)identifier {
    if (!identifier.length) return nil;
    /* The two Nemotron packages are one choice; the same family name reaches
     * the transcript version, the Dettagli column and the sheet. */
    if (ascolto_nemotron_bits(identifier.UTF8String)) return ASTR(@"Nemotron 3.5 Transcribe");
    if (self.localModels) {
        ascolto_local_models_snapshot_t snapshot;
        ascolto_local_models_snapshot(self.localModels, &snapshot);
        for (int index = 0; index < ASCOLTO_LOCAL_MODEL_COUNT; index++) {
            if (snapshot.models[index].id[0] && [identifier isEqual:@(snapshot.models[index].id)]) return @(snapshot.models[index].name);
        }
    }
    if ([identifier isEqual:@"whistle"]) return @"Whistle";
    return identifier;
}

/* Full paths of the call's saved files, one per file name, in reading order. */
- (NSArray<NSString*>*)existingFilesFor:(AscoltoCallRecord*)call {
    NSMutableArray<NSString*>* paths = [NSMutableArray array];
    NSMutableSet<NSString*>* names = [NSMutableSet set];
    /* The history queue already checked which files are readable. */
    NSDictionary<NSString*, NSString*>* artifacts = self.detail.readableArtifacts ?: @{};
    NSMutableArray<NSString*>* candidates = [NSMutableArray array];
    for (NSString* kind in @[@"audio_m4a", @"audio_mic_flac", @"audio_sys_flac", @"transcript_md", @"recap_md"])
        if (artifacts[kind].length) [candidates addObject:artifacts[kind]];
    if (ascolto_file_exists(call.translationPath)) [candidates addObject:call.translationPath];
    for (NSString* path in candidates) {
        NSString* name = path.lastPathComponent;
        if (!name.length || [names containsObject:name]) continue;
        [names addObject:name];
        [paths addObject:path];
    }
    return paths;
}

/* A saved file shown as a link: the name in the accent colour, the full path
 * as its tooltip, and a click opens it in its default app. */
- (NSButton*)detailFileLink:(NSString*)path {
    NSButton* link = [AscoltoFileLink buttonWithTitle:path.lastPathComponent target:self action:@selector(openDetailFile:)];
    link.identifier = @"detailFile";
    link.bordered = NO;
    link.focusRingType = NSFocusRingTypeNone;
    link.alignment = NSTextAlignmentLeft;
    link.toolTip = path;
    link.accessibilityHelp = path;
    link.cell.representedObject = path;
    link.cell.lineBreakMode = NSLineBreakByTruncatingMiddle;
    link.attributedTitle = [[NSAttributedString alloc] initWithString:path.lastPathComponent attributes:@{
        NSFontAttributeName: [AscoltoTheme bodyFont],
        NSForegroundColorAttributeName: AscoltoTheme.accent,
    }];
    [link setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return link;
}

- (void)openDetailFile:(NSButton*)sender {
    NSString* path = sender.cell.representedObject;
    if ([path isKindOfClass:NSString.class] && path.length && self.openPath) self.openPath(path);
}

- (NSView*)avatarForName:(NSString*)name index:(NSInteger)index {
    AscoltoFillView* avatar = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    avatar.fillColor = [AscoltoTheme speakerFill:index];
    avatar.cornerRadius = 11;
    avatar.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* initial = [AscoltoTheme label:ascolto_initial(name) font:[AscoltoTheme semiboldFontOfSize:11] color:[AscoltoTheme speakerInk:index]];
    initial.alignment = NSTextAlignmentCenter;
    initial.translatesAutoresizingMaskIntoConstraints = NO;
    [avatar addSubview:initial];
    [NSLayoutConstraint activateConstraints:@[
        [avatar.widthAnchor constraintEqualToConstant:22],
        [avatar.heightAnchor constraintEqualToConstant:22],
        [initial.centerXAnchor constraintEqualToAnchor:avatar.centerXAnchor],
        [initial.centerYAnchor constraintEqualToAnchor:avatar.centerYAnchor],
    ]];
    return avatar;
}

- (NSView*)detailColumnFor:(AscoltoCallRecord*)call {
    NSView* card = [AscoltoTheme cardView];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [card.widthAnchor constraintEqualToConstant:236].active = YES;
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    AscoltoCallsDocument* document = [[AscoltoCallsDocument alloc] initWithFrame:NSMakeRect(0, 0, 200, 300)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    NSStackView* stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:document.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:document.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:document.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];
    [card addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [scroll.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [scroll.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20],
    ]];

    NSTextField* heading = [AscoltoTheme label:ASTR(@"Details") font:[AscoltoTheme semiboldFontOfSize:17] color:AscoltoTheme.ink];
    [stack addArrangedSubview:heading];
    [stack.widthAnchor constraintEqualToAnchor:heading.widthAnchor].active = YES;
    NSView* previous = heading;

    NSTextField* people = [AscoltoTheme label:ASTR(@"Participants") font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    [stack setCustomSpacing:20 afterView:previous];
    [stack addArrangedSubview:people];
    previous = people;
    NSArray<NSString*>* labels = self.detail.speakerLabels;
    if (labels.count) {
        for (NSUInteger index = 0; index < labels.count; index++) {
            NSString* name = AscoltoSpeakerName(labels[index]);
            NSView* avatar = [self avatarForName:name index:(NSInteger)index];
            avatar.identifier = [@"detailAvatar:" stringByAppendingString:labels[index]];
            NSView* nameLabel = [self participantButtonForLabel:labels[index] index:(NSInteger)index name:name];
            NSStackView* row = [NSStackView stackViewWithViews:@[avatar, nameLabel]];
            row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
            row.alignment = NSLayoutAttributeCenterY;
            row.spacing = 9;
            [stack setCustomSpacing:index ? 8 : 10 afterView:previous];
            [stack addArrangedSubview:row];
            previous = row;
        }
    } else {
        NSString* count = call.participants == 1 ? ASTR(@"1 participant")
            : [NSString stringWithFormat:@"%@ %@", [call participantsText], ASTR(@"participants")];
        NSTextField* fallback = [AscoltoTheme label:count font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted];
        [stack setCustomSpacing:10 afterView:previous];
        [stack addArrangedSubview:fallback];
        previous = fallback;
    }

    NSView* rule = [AscoltoTheme ruleView];
    rule.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:18 afterView:previous];
    [stack addArrangedSubview:rule];
    [stack.widthAnchor constraintEqualToAnchor:rule.widthAnchor].active = YES;
    [rule.heightAnchor constraintEqualToConstant:1].active = YES;
    previous = rule;

    NSTextField* modelLabel = [AscoltoTheme label:ASTR(@"Transcription model") font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    [stack setCustomSpacing:16 afterView:previous];
    [stack addArrangedSubview:modelLabel];
    previous = modelLabel;
    NSString* model = [self transcriptionModelName:self.detail.transcriptionModelID];
    NSString* modelValue = model.length ? [NSString stringWithFormat:@"%@ · %@", model, ASTR(@"on this Mac")] : @"—";
    [stack setCustomSpacing:5 afterView:previous];
    NSTextField* modelName = [self detailLabel:modelValue toStack:stack font:[AscoltoTheme mediumFontOfSize:13] color:AscoltoTheme.ink];
    previous = modelName;

    rule = [AscoltoTheme ruleView];
    rule.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:18 afterView:previous];
    [stack addArrangedSubview:rule];
    [stack.widthAnchor constraintEqualToAnchor:rule.widthAnchor].active = YES;
    [rule.heightAnchor constraintEqualToConstant:1].active = YES;
    previous = rule;

    NSTextField* filesLabel = [AscoltoTheme label:ASTR(@"Files") font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    [stack setCustomSpacing:16 afterView:previous];
    [stack addArrangedSubview:filesLabel];
    previous = filesLabel;
    NSArray<NSString*>* files = [self existingFilesFor:call];
    if (!files.count) {
        NSTextField* none = [AscoltoTheme label:ASTR(@"No saved files") font:[AscoltoTheme bodyFont] color:AscoltoTheme.muted];
        [stack setCustomSpacing:6 afterView:previous];
        [stack addArrangedSubview:none];
        return card;
    }
    for (NSUInteger index = 0; index < files.count; index++) {
        [stack setCustomSpacing:index ? 5 : 6 afterView:previous];
        NSButton* link = [self detailFileLink:files[index]];
        [stack addArrangedSubview:link];
        [link.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor].active = YES;
        previous = link;
    }
    return card;
}

- (NSButton*)detailTabButton:(NSInteger)tab title:(NSString*)title {
    NSButton* button = [NSButton buttonWithTitle:title target:self action:@selector(changeDetailTab:)];
    button.tag = tab;
    button.bordered = NO;
    button.focusRingType = NSFocusRingTypeNone;
    button.identifier = @[@"detailTabSummary", @"detailTabTranscript", @"detailTabActivity"][tab];
    [button setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self applyDetailTabStyle:button];
    return button;
}

- (void)applyDetailTabStyle:(NSButton*)button {
    BOOL selected = button.tag == self.detailTab;
    NSString* title = button.tag < (NSInteger)self.detailTabTitles.count ? self.detailTabTitles[button.tag] : button.title;
    NSDictionary* attributes = @{
        NSFontAttributeName: selected ? [AscoltoTheme semiboldFontOfSize:14] : [AscoltoTheme mediumFontOfSize:14],
        NSForegroundColorAttributeName: selected ? AscoltoTheme.ink : AscoltoTheme.muted,
    };
    button.attributedTitle = [[NSAttributedString alloc] initWithString:title ?: @"" attributes:attributes];
}

- (NSView*)detailUnderlineFor:(NSButton*)button {
    AscoltoFillView* underline = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    underline.fillColor = AscoltoTheme.ink;
    underline.cornerRadius = 1;
    underline.translatesAutoresizingMaskIntoConstraints = NO;
    return underline;
}

- (NSView*)detailTabsView {
    NSView* strip = [[NSView alloc] initWithFrame:NSZeroRect];
    strip.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableArray<NSButton*>* buttons = [NSMutableArray array];
    for (NSInteger tab = 0; tab < (NSInteger)self.detailTabTitles.count; tab++)
        [buttons addObject:[self detailTabButton:tab title:self.detailTabTitles[tab]]];
    NSStackView* row = [NSStackView stackViewWithViews:buttons];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 26;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [strip addSubview:row];
    NSView* rule = [AscoltoTheme ruleView];
    rule.translatesAutoresizingMaskIntoConstraints = NO;
    [strip addSubview:rule];
    NSView* underline = [self detailUnderlineFor:buttons[self.detailTab]];
    [strip addSubview:underline];
    NSButton* selected = buttons[self.detailTab];
    [NSLayoutConstraint activateConstraints:@[
        [underline.leadingAnchor constraintEqualToAnchor:selected.leadingAnchor],
        [underline.trailingAnchor constraintEqualToAnchor:selected.trailingAnchor],
        [underline.heightAnchor constraintEqualToConstant:2],
        [strip.heightAnchor constraintEqualToConstant:36],
        [row.leadingAnchor constraintEqualToAnchor:strip.leadingAnchor constant:2],
        [row.topAnchor constraintEqualToAnchor:strip.topAnchor],
        [row.bottomAnchor constraintEqualToAnchor:strip.bottomAnchor constant:-6],
        [rule.leadingAnchor constraintEqualToAnchor:strip.leadingAnchor],
        [rule.trailingAnchor constraintEqualToAnchor:strip.trailingAnchor],
        [rule.bottomAnchor constraintEqualToAnchor:strip.bottomAnchor],
        [rule.heightAnchor constraintEqualToConstant:1],
        [underline.centerYAnchor constraintEqualToAnchor:rule.centerYAnchor],
    ]];
    return strip;
}

- (NSView*)detailHeaderViewFor:(AscoltoCallRecord*)call {
    NSStackView* header = [[NSStackView alloc] initWithFrame:NSZeroRect];
    header.orientation = NSUserInterfaceLayoutOrientationVertical;
    header.alignment = NSLayoutAttributeLeading;
    header.spacing = 0;
    header.translatesAutoresizingMaskIntoConstraints = NO;

    NSButton* back = [NSButton buttonWithTitle:ASTR(@"‹ Calls") target:self action:@selector(back:)];
    back.bordered = NO;
    back.focusRingType = NSFocusRingTypeNone;
    back.identifier = @"detailBack";
    back.attributedTitle = [[NSAttributedString alloc] initWithString:ASTR(@"‹ Calls") attributes:@{
        NSFontAttributeName: [AscoltoTheme mediumFontOfSize:13],
        NSForegroundColorAttributeName: AscoltoTheme.accent,
    }];
    /* The whole toolbar-height strip is the target, not just the glyphs. */
    back.alignment = NSTextAlignmentLeft;
    back.translatesAutoresizingMaskIntoConstraints = NO;
    [back.heightAnchor constraintEqualToConstant:28].active = YES;
    [back.widthAnchor constraintGreaterThanOrEqualToConstant:80].active = YES;
    [header addArrangedSubview:back];
    [header setCustomSpacing:6 afterView:back];

    NSTextField* title = [AscoltoTheme label:call.title font:[AscoltoTheme displayFont] color:AscoltoTheme.ink];
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.maximumNumberOfLines = 1;
    [title setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [title setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSMutableArray<NSView*>* titleViews = [NSMutableArray arrayWithObject:self.renaming ? [self titleEditorFor:call] : title];
    [titleViews addObject:spacer];
    /* Header actions in board order: more menu, show in Finder, rename, delete.
     * The call being recorded keeps its files away from the Trash. */
    AscoltoIconButton* more = [AscoltoIconButton symbol:@"ellipsis" accessibilityLabel:ASTR(@"More actions") target:nil action:NULL];
    more.image = verticalEllipsisImage();
    more.identifier = @"detailMore";
    more.menu = [self detailMoreMenu];
    [titleViews addObject:more];
    if (call.folderPath.length) {
        NSButton* reveal = [AscoltoIconButton symbol:@"folder" accessibilityLabel:ASTR(@"Show in Finder") target:self action:@selector(openFolder:)];
        reveal.identifier = @"detailShowInFinder";
        [titleViews addObject:reveal];
    }
    NSButton* rename = [AscoltoIconButton symbol:@"pencil" accessibilityLabel:ASTR(@"Rename") target:self action:@selector(beginRename:)];
    rename.identifier = @"detailRename";
    [titleViews addObject:rename];
    if (![self isRecordingCall:call]) {
        AscoltoIconButton* remove = [AscoltoIconButton symbol:@"trash" accessibilityLabel:ASTR(@"Delete") target:self action:@selector(confirmDelete:)];
        remove.identifier = @"detailDelete";
        remove.fillColor = [AscoltoTheme toneFill:AscoltoToneRequired];
        remove.contentTintColor = [AscoltoTheme toneInk:AscoltoToneRequired];
        [titleViews addObject:remove];
    } else {
        /* The call being recorded acts on its session from here, as the card
         * does: pause and a stop that confirms first, instead of Delete. */
        AscoltoHeaderRecordingButton* pause = [self detailSessionButton:@"detailPause" symbol:@"pause.fill"
            label:ASTR(@"Pause") red:NO action:@selector(detailPausePressed:)];
        [titleViews addObject:pause];
        AscoltoHeaderRecordingButton* stop = [self detailSessionButton:@"detailStop" symbol:@"stop.fill"
            label:ASTR(@"Stop") red:YES action:@selector(detailStopPressed:)];
        [titleViews addObject:stop];
        self.detailPause = pause;
        self.detailStop = stop;
        [self updateDetailSessionControlsWithValues:self.snapshot ? self.snapshot() : @{}];
    }
    NSStackView* titleRow = [NSStackView stackViewWithViews:titleViews];
    titleRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    titleRow.alignment = NSLayoutAttributeCenterY;
    titleRow.spacing = 8;
    [header addArrangedSubview:titleRow];
    [header.widthAnchor constraintEqualToAnchor:titleRow.widthAnchor].active = YES;
    [header setCustomSpacing:6 afterView:titleRow];

    NSTextField* meta = self.renaming
        ? [AscoltoTheme label:ASTR(@"Press Return to save · Esc to cancel") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted]
        : [AscoltoTheme label:[self detailMetaFor:call] font:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    meta.identifier = self.renaming ? @"detailRenameHint" : @"detailMeta";
    [header addArrangedSubview:meta];
    [header setCustomSpacing:20 afterView:meta];
    NSString* callMessage = [self messageFor:self.selected];
    if (callMessage.length) {
        NSTextField* message = [AscoltoTheme label:callMessage font:[AscoltoTheme captionFont]
                                             color:[AscoltoTheme toneInk:AscoltoToneRequired]];
        message.identifier = @"detailActionMessage";
        [header setCustomSpacing:6 afterView:meta];
        [header addArrangedSubview:message];
        [header setCustomSpacing:20 afterView:message];
    }

    NSView* tabs = [self detailTabsView];
    [header addArrangedSubview:tabs];
    [header.widthAnchor constraintEqualToAnchor:tabs.widthAnchor].active = YES;
    return header;
}

/* Overflow menu of every tab. The caption is part of the item, so copying
 * diagnostics says what it contains before the click. */
- (NSMenu*)detailMoreMenu {
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    NSMenuItem* copy = [[NSMenuItem alloc] initWithTitle:@"" action:@selector(copyCallDiagnostics:) keyEquivalent:@""];
    copy.identifier = @"detailCopyDiagnostics";
    copy.target = self;
    copy.enabled = YES;
    NSString* title = ASTR(@"Copy diagnostics");
    NSString* caption = ASTR(@"No audio or call text");
    NSMutableAttributedString* text = [[NSMutableAttributedString alloc] initWithString:[title stringByAppendingFormat:@"\n%@", caption]];
    [text addAttributes:@{NSFontAttributeName: [AscoltoTheme mediumFontOfSize:13],
                          NSForegroundColorAttributeName: AscoltoTheme.ink}
                  range:NSMakeRange(0, title.length)];
    [text addAttributes:@{NSFontAttributeName: [AscoltoTheme captionFont],
                          NSForegroundColorAttributeName: AscoltoTheme.muted}
                  range:NSMakeRange(title.length + 1, caption.length)];
    copy.attributedTitle = text;
    [menu addItem:copy];
    return menu;
}

/* One of the two session actions the detail of the recording call keeps in its
 * header: a quiet tile for pause, the destructive red for stop. */
- (AscoltoHeaderRecordingButton*)detailSessionButton:(NSString*)identifier symbol:(NSString*)symbol
                                              label:(NSString*)label red:(BOOL)red action:(SEL)action {
    AscoltoHeaderRecordingButton* button = [[AscoltoHeaderRecordingButton alloc] initWithFrame:NSZeroRect];
    button.identifier = identifier;
    button.bordered = NO;
    button.wantsLayer = YES;
    button.layer.cornerRadius = 10;
    button.focusRingType = NSFocusRingTypeNone;
    button.imageScaling = NSImageScaleProportionallyDown;
    button.imagePosition = NSImageOnly;
    button.target = self;
    button.action = action;
    button.toolTip = label;
    button.accessibilityLabel = label;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.widthConstraint = [button.widthAnchor constraintEqualToConstant:36];
    [NSLayoutConstraint activateConstraints:@[button.widthConstraint,
        [button.heightAnchor constraintEqualToConstant:36]]];
    button.fillColor = red ? [AscoltoTheme toneFill:AscoltoToneRequired] : AscoltoTheme.field;
    button.inkColor = red ? [AscoltoTheme toneInk:AscoltoToneRequired] : AscoltoTheme.ink;
    [button setSymbol:symbol pointSize:14];
    return button;
}

/* The header of the recording call follows the same state as the card, without
 * re-rendering the detail when only pause or the saving state changed. */
- (void)updateDetailSessionControlsWithValues:(NSDictionary*)values {
    AscoltoHeaderRecordingButton* pause = self.detailPause;
    AscoltoHeaderRecordingButton* stop = self.detailStop;
    if (!pause && !stop) return;
    BOOL paused = [values[@"paused"] boolValue];
    BOOL saving = [values[@"state"] integerValue] == ASCOLTO_STATE_STOPPING;
    if (pause) {
        NSString* label = paused ? ASTR(@"Continue") : ASTR(@"Pause");
        if (![pause.accessibilityLabel isEqualToString:label]) {
            [pause setSymbol:(paused ? @"play.fill" : @"pause.fill") pointSize:14];
            pause.toolTip = label;
            pause.accessibilityLabel = label;
        }
        pause.enabled = !saving;
    }
    if (stop) {
        [stop setConfirming:self.stopConfirming];
        stop.enabled = !saving;
    }
}

- (void)detailPausePressed:(id)sender {
    (void)sender;
    [self recordingPausePressed];
}

- (void)detailStopPressed:(id)sender {
    (void)sender;
    [self recordingStopPressed];
}

/* Rename edits the title in place, in the header's own type size. */
- (NSView*)titleEditorFor:(AscoltoCallRecord*)call {
    AscoltoFillView* box = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    box.identifier = @"detailRenameBox";
    box.fillColor = AscoltoTheme.card;
    box.borderColor = AscoltoTheme.accent;
    box.borderWidth = 2;
    box.cornerRadius = 12;
    box.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField* field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    field.identifier = @"detailTitleField";
    field.bordered = NO;
    field.bezeled = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.font = [AscoltoTheme displayFont];
    field.textColor = AscoltoTheme.ink;
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    field.stringValue = call.title;
    field.delegate = self;
    field.accessibilityLabel = ASTR(@"Rename");
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [box.widthAnchor constraintEqualToConstant:480],
        [box.heightAnchor constraintEqualToConstant:46],
        [field.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:10],
        [field.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-10],
        [field.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
    ]];
    self.titleField = field;
    return box;
}

/* The call being recorded cannot be deleted, and its files stay put. */
/* The recording card opens the call being recorded, as any card opens its
 * call. A session that just started may not be in the list yet: its record is
 * built from the snapshot and filled when the history reloads. */
- (void)openRecordingCall {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    int64_t session = [values[@"recordingSessionID"] longLongValue];
    if (session <= 0) return;
    AscoltoCallRecord* record = nil;
    for (AscoltoCallRecord* call in self.calls)
        if (call.sessionID == session) { record = call; break; }
    if (!record) {
        record = [[AscoltoCallRecord alloc] init];
        record.sessionID = session;
        record.title = [values[@"callTitle"] length] ? values[@"callTitle"] : ASTR(@"Recording");
        record.machineState = @"recording";
        record.started = [NSDate dateWithTimeIntervalSinceNow:-[values[@"elapsed"] doubleValue]];
    }
    [self selectCall:record];
}

- (BOOL)isRecordingCall:(AscoltoCallRecord*)call {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    int64_t session = [values[@"recordingSessionID"] longLongValue];
    return call && session > 0 && session == call.sessionID && [values[@"state"] integerValue] != ASCOLTO_STATE_IDLE;
}

- (NSString*)editedTitle {
    NSText* editor = self.titleField.currentEditor;
    NSString* text = editor ? editor.string : self.titleField.stringValue;
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (void)beginRename:(id)sender {
    (void)sender;
    if (!self.selected || self.renaming) return;
    self.renaming = YES;
    [self clearActionMessage];
    [self renderDetail];
    [self.view.window makeFirstResponder:self.titleField];
    [self.titleField selectText:nil];
}

- (void)cancelRename {
    self.renaming = NO;
    self.titleField = nil;
    [self renderDetail];
}

/* Return saves; an empty title restores the previous one instead of saving it. */
- (void)commitRename {
    AscoltoCallRecord* call = self.selected;
    NSString* title = [self editedTitle];
    self.renaming = NO;
    self.titleField = nil;
    if (!call) { [self renderDetail]; return; }
    if (!title.length || [title isEqual:call.title]) { [self renderDetail]; return; }
    call.title = title;
    [self clearActionMessage];
    [self renderDetail];
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoRenameCall(config, call.sessionID, title, ^(BOOL saved) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!saved) {
            strongSelf.actionMessage = ASTR(@"The call could not be renamed.");
            [strongSelf reload];
            return;
        }
        [strongSelf reload];
    });
}

#pragma mark - Speaker rename

/* A speaker name opens a small editor over the transcript, like the board:
 * the name itself, the calendar's attendees as one-click suggestions and the
 * keyboard hint. Return saves it for the whole call, Escape leaves the archive
 * alone. */
- (void)beginSpeakerRename:(NSButton*)sender {
    if (self.renaming || !self.detail || !self.detailContainer) return;
    NSInteger index = sender.tag;
    if (index < 0 || index >= (NSInteger)self.detail.turns.count) return;
    AscoltoCallTurn* turn = self.detail.turns[(NSUInteger)index];
    [self beginSpeakerRenameForLabel:turn.speakerLabel channel:turn.channel from:sender];
    self.speakerTurnIndex = [self turnsEditable] && turn.utteranceID ? index : -1;
    if (self.speakerTurnIndex >= 0) [self addTurnMoveSectionForTurn:turn];
}

/* Opened from one turn, the editor also moves just that turn: to another
 * speaker of its channel or to a new one. */
- (void)addTurnMoveSectionForTurn:(AscoltoCallTurn*)turn {
    AscoltoFillView* card = (AscoltoFillView*)self.speakerEditor;
    if (!card) return;
    NSTextField* label = [AscoltoTheme label:ASTR(@"Only this turn →")
        font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    label.identifier = @"speakerMoveLabel";
    NSMutableArray<NSView*>* pills = [NSMutableArray array];
    NSMutableArray<NSString*>* labels = [[self otherSpeakersForTurn:turn] mutableCopy];
    [labels addObject:@""];
    for (NSString* other in labels) {
        NSString* title = other.length ? AscoltoSpeakerName(other) : ASTR(@"New speaker");
        AscoltoButton* pill = [AscoltoButton title:title style:AscoltoButtonStylePlain target:self action:@selector(moveTurnToSpeaker:)];
        pill.identifier = [@"turnMove:" stringByAppendingString:other];
        pill.tag = self.speakerTurnIndex;
        pill.layer.cornerRadius = 13;
        CGFloat textWidth = ceil([title sizeWithAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium]}].width);
        [pill.widthAnchor constraintGreaterThanOrEqualToConstant:textWidth + 24].active = YES;
        [pill.heightAnchor constraintEqualToConstant:26].active = YES;
        [pills addObject:pill];
        if (pills.count >= 4) break;
    }
    NSStackView* row = [NSStackView stackViewWithViews:pills];
    row.identifier = @"speakerMoveRow";
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 6;
    NSStackView* section = [NSStackView stackViewWithViews:@[label, row]];
    section.orientation = NSUserInterfaceLayoutOrientationVertical;
    section.alignment = NSLayoutAttributeLeading;
    section.spacing = 6;
    section.translatesAutoresizingMaskIntoConstraints = NO;
    /* The card grows downward from its top edge to make room. */
    NSRect frame = card.frame;
    frame.size.height += 52;
    frame.origin.y -= 52;
    if (frame.origin.y < 4) frame.origin.y = 4;
    card.frame = frame;
    for (NSView* view in card.subviews) {
        if (view.translatesAutoresizingMaskIntoConstraints) continue;
    }
    [card addSubview:section];
    NSView* hint = nil;
    for (NSView* view in card.subviews) if ([view.identifier isEqual:@"speakerRenameHint"]) hint = view;
    [NSLayoutConstraint activateConstraints:@[
        [section.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [section.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-12],
        [section.topAnchor constraintEqualToAnchor:(hint ?: card).bottomAnchor constant:hint ? 10 : 12],
    ]];
}

- (void)beginParticipantRename:(NSButton*)sender {
    if (self.renaming || !self.detail || !self.detailContainer) return;
    NSInteger index = sender.tag;
    NSArray<NSString*>* labels = self.detail.speakerLabels ?: @[];
    NSArray<NSString*>* channels = self.detail.speakerChannels ?: @[];
    if (index < 0 || index >= (NSInteger)labels.count || index >= (NSInteger)channels.count) return;
    [self beginSpeakerRenameForLabel:labels[(NSUInteger)index] channel:channels[(NSUInteger)index] from:sender];
}

- (void)beginSpeakerRenameForLabel:(NSString*)label channel:(NSString*)channel from:(NSButton*)anchor {
    if (!label.length || !channel.length) return;
    [self dismissSpeakerEditor];
    self.speakerLabel = label;
    self.speakerChannel = channel;
    [self clearActionMessage];
    [self showSpeakerEditorFrom:anchor];
}

- (void)showSpeakerEditorFrom:(NSButton*)anchor {
    NSArray<NSString*>* suggestions = self.detail.attendees ?: @[];
    CGFloat width = 286;
    NSRect anchorRect = [anchor convertRect:anchor.bounds toView:self.detailContainer];
    CGFloat height = suggestions.count ? 134 : 86;
    CGFloat x = MIN(MAX(4, NSMinX(anchorRect) - 5),
                    MAX(4, NSWidth(self.detailContainer.bounds) - width - 4));
    CGFloat y = NSMinY(anchorRect) - height - 6;
    if (y < 4)
        y = MIN(NSHeight(self.detailContainer.bounds) - height - 4, NSMaxY(anchorRect) + 6);

    AscoltoFillView* card = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(x, y, width, height)];
    card.identifier = @"speakerRename";
    card.fillColor = AscoltoTheme.card;
    card.borderColor = AscoltoTheme.rule;
    card.borderWidth = 1;
    card.cornerRadius = 14;
    card.wantsLayer = YES;
    card.layer.shadowColor = NSColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.14f;
    card.layer.shadowRadius = 14;
    card.layer.shadowOffset = NSMakeSize(0, -4);
    [self.detailContainer addSubview:card];
    self.speakerEditor = card;

    AscoltoFillView* box = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    box.identifier = @"speakerRenameBox";
    box.fillColor = AscoltoTheme.card;
    box.borderColor = AscoltoTheme.accent;
    box.borderWidth = 1.5;
    box.cornerRadius = 9;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    field.identifier = @"speakerRenameField";
    field.bordered = NO;
    field.bezeled = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.editable = YES;
    field.selectable = YES;
    field.font = [NSFont systemFontOfSize:14 weight:NSFontWeightRegular];
    field.textColor = AscoltoTheme.ink;
    field.stringValue = AscoltoSpeakerName(self.speakerLabel);
    field.delegate = self;
    field.accessibilityLabel = ASTR(@"Rename speaker");
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:field];
    [card addSubview:box];
    NSMutableArray<NSLayoutConstraint*>* constraints = [NSMutableArray arrayWithArray:@[
        [box.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [box.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [box.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [box.heightAnchor constraintEqualToConstant:36],
        [field.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:10],
        [field.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-10],
        [field.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
    ]];
    NSView* previous = box;
    if (suggestions.count) {
        NSTextField* calendar = [AscoltoTheme label:ASTR(@"From the calendar")
            font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
        calendar.identifier = @"speakerSuggestionsLabel";
        calendar.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:calendar];
        NSMutableArray<NSView*>* pills = [NSMutableArray array];
        /* Only the attendees that fit on one line; a long calendar never
         * breaks the card's layout. */
        CGFloat available = width - 24;
        CGFloat used = 0;
        for (NSString* name in suggestions) {
            CGFloat pillWidth = MIN(available,
                ceil([name sizeWithAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium]}].width) + 24);
            if (pills.count && used + 6 + pillWidth > available) break;
            used += (pills.count ? 6 : 0) + pillWidth;
            AscoltoButton* pill = [AscoltoButton title:name style:AscoltoButtonStylePlain target:self action:@selector(applySpeakerSuggestion:)];
            pill.identifier = [@"speakerSuggestion:" stringByAppendingString:name];
            pill.layer.cornerRadius = 14;
            [pill.widthAnchor constraintGreaterThanOrEqualToConstant:pillWidth].active = YES;
            [pill.heightAnchor constraintEqualToConstant:28].active = YES;
            [pills addObject:pill];
        }
        NSStackView* row = [NSStackView stackViewWithViews:pills];
        row.identifier = @"speakerSuggestions";
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeCenterY;
        row.spacing = 6;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:row];
        [constraints addObjectsFromArray:@[
            [calendar.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
            [calendar.topAnchor constraintEqualToAnchor:box.bottomAnchor constant:10],
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
            [row.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-12],
            [row.topAnchor constraintEqualToAnchor:calendar.bottomAnchor constant:6],
            [row.heightAnchor constraintEqualToConstant:28],
        ]];
        previous = row;
    }
    NSTextField* hint = [AscoltoTheme label:ASTR(@"Applies to the whole call · Return to save")
        font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    hint.identifier = @"speakerRenameHint";
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:hint];
    [constraints addObjectsFromArray:@[
        [hint.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [hint.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-12],
        [hint.topAnchor constraintEqualToAnchor:previous.bottomAnchor constant:8],
    ]];
    [NSLayoutConstraint activateConstraints:constraints];
    self.speakerField = field;
    [self.view.window makeFirstResponder:field];
    [field selectText:nil];
}

- (void)applySpeakerSuggestion:(NSButton*)sender {
    if (!self.speakerField) return;
    self.speakerField.stringValue = sender.title ?: @"";
    [self.view.window makeFirstResponder:self.speakerField];
    [self.speakerField selectText:nil];
}

- (void)dismissSpeakerEditor {
    [self.speakerEditor removeFromSuperview];
    self.speakerEditor = nil;
    self.speakerField = nil;
    self.speakerLabel = nil;
    self.speakerChannel = nil;
}

- (void)cancelSpeakerRename {
    [self dismissSpeakerEditor];
}

- (NSString*)editedSpeakerName {
    NSText* editor = self.speakerField.currentEditor;
    NSString* text = editor ? editor.string : self.speakerField.stringValue;
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

/* The name applies to every turn of the speaker in this call. Typing a name
 * another speaker already shows merges the two, keeping each utterance. */
- (void)commitSpeakerRename {
    AscoltoCallRecord* call = self.selected;
    NSString* label = self.speakerLabel;
    NSString* channel = self.speakerChannel;
    NSString* name = [self editedSpeakerName];
    [self dismissSpeakerEditor];
    if (!call || !label.length || !channel.length || !name.length) return;
    if ([name caseInsensitiveCompare:AscoltoSpeakerName(label)] == NSOrderedSame) return;
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    [self clearActionMessage];
    __weak AscoltoCallsViewController* weakSelf = self;
    /* The rename belongs to the transcript version on screen. */
    int64_t speakerSession = self.detail.shownSessionID > 0 ? self.detail.shownSessionID : call.sessionID;
    AscoltoRenameSpeaker(config, speakerSession, channel, label, name, ^(BOOL saved) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.selected || strongSelf.selected.sessionID != call.sessionID) return;
        if (!saved) {
            strongSelf.actionMessage = ASTR(@"The speaker could not be renamed.");
            [strongSelf renderDetail];
            return;
        }
        [strongSelf reload];
    });
}

#pragma mark - Cloud retranscription

- (void)dismissCloudConfirmation {
    [self.cloudOverlay removeFromSuperview];
    self.cloudOverlay = nil;
}

/* What the confirmation showed is what gets sent, checked again by the worker. */
- (NSDictionary*)cloudTranscriptionRequest {
    NSMutableDictionary* request = [NSMutableDictionary dictionary];
    request[@"action"] = @"transcription";
    request[@"session_id"] = @(self.cloudSessionID);
    if (self.cloudProviderCode.length) request[@"expected_provider"] = self.cloudProviderCode;
    if (self.cloudModelID.length) request[@"expected_model"] = self.cloudModelID;
    return request;
}

/* Saved audio leaves the Mac, so it confirms first, as the board draws it: what
 * is sent, to whom and with which model. Nothing leaves before this click. */
- (void)confirmCloudRetranscription:(id)sender {
    (void)sender;
    AscoltoCallRecord* call = self.selected;
    if (!call || ![self cloudTranscriptionOffered]) return;
    [self dismissCloudConfirmation];
    self.cloudSessionID = call.sessionID;
    self.cloudProviderCode = self.detail.cloudTranscriptionProviderCode;
    self.cloudModelID = self.detail.cloudTranscriptionModelID;
    if (self.renaming) { self.renaming = NO; self.titleField = nil; [self renderDetail]; }
    NSView* host = self.view.window.contentView ?: self.view;
    NSString* headingText = [NSString stringWithFormat:ASTR(@"Transcribe “%@” in the cloud?"), call.title];
    AscoltoFillView* veil = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    veil.identifier = @"cloudConfirmation";
    veil.fillColor = [AscoltoTheme.ink colorWithAlphaComponent:0.35];
    veil.accessibilityRole = NSAccessibilityGroupRole;
    veil.accessibilityLabel = headingText;
    veil.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:veil];
    [NSLayoutConstraint activateConstraints:@[
        [veil.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [veil.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [veil.topAnchor constraintEqualToAnchor:host.topAnchor],
        [veil.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
    ]];
    self.cloudOverlay = veil;

    AscoltoFillView* card = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    card.fillColor = AscoltoTheme.card;
    card.cornerRadius = 14;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [veil addSubview:card];

    NSTextField* heading = [AscoltoTheme label:headingText font:[AscoltoTheme semiboldFontOfSize:17] color:AscoltoTheme.ink];
    heading.identifier = @"cloudConfirmationTitle";
    heading.maximumNumberOfLines = 2;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* body = [AscoltoTheme label:ASTR(@"This call's saved audio leaves the Mac.")
                                       font:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    body.identifier = @"cloudConfirmationBody";
    body.translatesAutoresizingMaskIntoConstraints = NO;

    /* What is sent, to whom and with which model, one column of facts. */
    NSArray<NSString*>* labels = @[ASTR(@"What"), ASTR(@"To whom"), ASTR(@"Model")];
    NSArray<NSString*>* values = @[
        [NSString stringWithFormat:@"%@ · %@", ASTR(@"Microphone and call audio"), [call durationText]],
        self.detail.cloudTranscriptionProvider ?: @"",
        self.detail.cloudTranscriptionModelID ?: @"",
    ];
    NSMutableArray<NSView*>* factRows = [NSMutableArray array];
    NSMutableArray<NSLayoutConstraint*>* factConstraints = [NSMutableArray array];
    for (NSUInteger index = 0; index < labels.count; index++) {
        NSTextField* label = [AscoltoTheme label:labels[index] font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        [label.widthAnchor constraintEqualToConstant:86].active = YES;
        [label setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSTextField* value = [AscoltoTheme label:values[index] font:[AscoltoTheme semiboldFontOfSize:12.5] color:AscoltoTheme.ink];
        value.lineBreakMode = NSLineBreakByTruncatingTail;
        [value setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView* fact = [NSStackView stackViewWithViews:@[label, value]];
        fact.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        fact.alignment = NSLayoutAttributeCenterY;
        fact.spacing = 0;
        fact.translatesAutoresizingMaskIntoConstraints = NO;
        [factRows addObject:fact];
    }
    AscoltoFillView* facts = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    facts.fillColor = AscoltoTheme.subtle;
    facts.cornerRadius = 10;
    facts.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView* factsStack = [NSStackView stackViewWithViews:factRows];
    factsStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    factsStack.alignment = NSLayoutAttributeLeading;
    factsStack.spacing = 12;
    factsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [facts addSubview:factsStack];

    AscoltoButton* cancel = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(cloudCancel:)];
    cancel.identifier = @"cloudCancel";
    cancel.accessibilityLabel = ASTR(@"Cancel");
    AscoltoButton* confirm = [AscoltoButton title:ASTR(@"Send and transcribe") style:AscoltoButtonStylePrimary target:self action:@selector(cloudSend:)];
    confirm.identifier = @"cloudConfirm";
    confirm.accessibilityLabel = ASTR(@"Send and transcribe");
    NSView* gap = [[NSView alloc] initWithFrame:NSZeroRect];
    [gap setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* buttons = [NSStackView stackViewWithViews:@[gap, cancel, confirm]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.alignment = NSLayoutAttributeCenterY;
    buttons.spacing = 12;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;

    [card addSubview:heading];
    [card addSubview:body];
    [card addSubview:facts];
    [card addSubview:buttons];
    NSFont* buttonFont = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:veil.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:veil.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:484],
        [heading.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [heading.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [heading.topAnchor constraintEqualToAnchor:card.topAnchor constant:23],
        [body.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [body.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [body.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:10],
        [facts.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [facts.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [facts.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:17],
        [factsStack.leadingAnchor constraintEqualToAnchor:facts.leadingAnchor constant:16],
        [factsStack.trailingAnchor constraintEqualToAnchor:facts.trailingAnchor constant:-16],
        [factsStack.topAnchor constraintEqualToAnchor:facts.topAnchor constant:15],
        [factsStack.bottomAnchor constraintEqualToAnchor:facts.bottomAnchor constant:-15],
        [buttons.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [buttons.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [buttons.topAnchor constraintEqualToAnchor:facts.bottomAnchor constant:20],
        [buttons.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-21],
        [cancel.widthAnchor constraintGreaterThanOrEqualToConstant:94],
        [cancel.heightAnchor constraintEqualToConstant:40],
        [confirm.widthAnchor constraintGreaterThanOrEqualToConstant:ceil([ASTR(@"Send and transcribe") sizeWithAttributes:@{NSFontAttributeName: buttonFont}].width) + 44],
        [confirm.heightAnchor constraintEqualToConstant:40],
    ]];
    for (NSView* fact in factRows)
        [factConstraints addObject:[fact.widthAnchor constraintEqualToAnchor:factsStack.widthAnchor]];
    [NSLayoutConstraint activateConstraints:factConstraints];
    [self.view.window makeFirstResponder:cancel];
}

- (void)cloudCancel:(id)sender {
    [self cloudSelectionCleared];
    (void)sender;
    [self dismissCloudConfirmation];
}

- (void)cloudSend:(id)sender {
    (void)sender;
    AscoltoCallRecord* call = self.selected;
    if (!call || [self cloudRunningFor:call] || self.cloudSessionID <= 0) { [self dismissCloudConfirmation]; return; }
    [self dismissCloudConfirmation];
    [self startCloudTranscriptionForCall:call];
}

/* The worker uploads this call's saved audio to the provider selected in
 * Settings and registers its result on this same session, in the background.
 * No second call is created and the local transcript is not replaced. */
- (void)startCloudTranscriptionForCall:(AscoltoCallRecord*)call {
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    char script[2300], python[2300];
    if (!config.length || ascolto_ai_worker_paths("ai_providers.py", script, sizeof(script), python, sizeof(python))) {
        self.actionMessage = ASTR(@"Cloud transcription is unavailable in this build.");
        self.actionMessageSession = call.sessionID;
        [self renderDetail];
        return;
    }
    NSData* input = [NSJSONSerialization dataWithJSONObject:[self cloudTranscriptionRequest]
                                                   options:0 error:NULL];
    [self cloudSelectionCleared];
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = @[@"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", @"PYTHONDONTWRITEBYTECODE=1", @(python), @"-B", @(script), @"--config", config];
    NSPipe* inPipe = [NSPipe pipe];
    NSPipe* outPipe = [NSPipe pipe];
    task.standardInput = inPipe;
    task.standardOutput = outPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    self.cloudTask = task;
    self.cloudRunningSession = call.sessionID;
    [self clearActionMessage];
    [self renderDetail];
    __weak AscoltoCallsViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData* output = nil;
        @try {
            if ([task launchAndReturnError:NULL]) {
                [inPipe.fileHandleForWriting writeData:input];
                [inPipe.fileHandleForWriting closeFile];
                output = [outPipe.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
            }
        } @catch (NSException* exception) {
            (void)exception;
        }
        NSDictionary* result = output ? [NSJSONSerialization JSONObjectWithData:output options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf || strongSelf.cloudTask != task) return;
            strongSelf.cloudTask = nil;
            if (strongSelf.cloudRunningSession == call.sessionID) strongSelf.cloudRunningSession = 0;
            if ([result[@"ok"] boolValue]) {
                /* The result belongs to this call: re-read it, never a new row. */
                [strongSelf loadDetailFor:call];
                return;
            }
            NSString* message = [result[@"message"] isKindOfClass:NSString.class] ? result[@"message"] : nil;
            strongSelf.actionMessage = message.length ? message
                : ASTR(@"Cloud transcription failed. The previous transcript is preserved.");
            strongSelf.actionMessageSession = call.sessionID;
            [strongSelf renderDetail];
        });
    });
}

- (void)dismissDeleteConfirmation {
    [self.deleteOverlay removeFromSuperview];
    self.deleteOverlay = nil;
    self.deleteTarget = nil;
    self.deleteTargets = nil;
}

#pragma mark - Multiple selection

- (void)buildSelectionBarIn:(NSStackView*)layout {
    AscoltoFillView* bar = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    bar.identifier = @"selectionBar";
    bar.fillColor = AscoltoTheme.field;
    bar.cornerRadius = 28;
    bar.hidden = YES;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* count = [AscoltoTheme label:@"" font:[AscoltoTheme semiboldFontOfSize:16] color:AscoltoTheme.ink];
    count.identifier = @"selectionCount";
    count.translatesAutoresizingMaskIntoConstraints = NO;
    AscoltoButton* cancel = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(endSelection:)];
    cancel.identifier = @"selectionCancel";
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    AscoltoDestructiveButton* remove = [AscoltoDestructiveButton title:[ASTR(@"Delete") stringByAppendingString:@"…"] target:self action:@selector(confirmDelete:)];
    remove.identifier = @"selectionDelete";
    remove.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:count];
    [bar addSubview:cancel];
    [bar addSubview:remove];
    [NSLayoutConstraint activateConstraints:@[
        [bar.heightAnchor constraintEqualToConstant:56],
        [count.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:24],
        [count.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [remove.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-8],
        [remove.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [remove.heightAnchor constraintEqualToConstant:40],
        [remove.widthAnchor constraintGreaterThanOrEqualToConstant:
            ceil([remove.title sizeWithAttributes:@{NSFontAttributeName: [AscoltoTheme semiboldFontOfSize:15]}].width) + 44],
        [cancel.trailingAnchor constraintEqualToAnchor:remove.leadingAnchor constant:-8],
        [cancel.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [cancel.heightAnchor constraintEqualToConstant:40],
        [cancel.widthAnchor constraintGreaterThanOrEqualToConstant:94],
    ]];
    [layout addArrangedSubview:bar];
    [bar.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    self.selectionBar = bar;
    self.selectionCount = count;
    self.selectionDelete = remove;
}

/* The checked calls in list order; the call being recorded is never one. */
- (NSArray<AscoltoCallRecord*>*)checkedCalls {
    NSMutableArray<AscoltoCallRecord*>* calls = [NSMutableArray array];
    for (AscoltoCallRecord* call in self.calls)
        if ([self.checkedSessions containsObject:@(call.sessionID)] && ![self isRecordingCall:call]) [calls addObject:call];
    return calls;
}

- (void)toggleChecked:(AscoltoCallRecord*)call {
    if (!call || [self isRecordingCall:call]) return;
    if (!self.checkedSessions) self.checkedSessions = [NSMutableOrderedSet orderedSet];
    NSNumber* session = @(call.sessionID);
    if ([self.checkedSessions containsObject:session]) [self.checkedSessions removeObject:session];
    else [self.checkedSessions addObject:session];
    [self updateSelectionBar];
    for (NSView* view in self.listStack.arrangedSubviews)
        if ([view isKindOfClass:AscoltoCallCardView.class])
            ((AscoltoCallCardView*)view).checked = [self.checkedSessions containsObject:@(((AscoltoCallCardView*)view).record.sessionID)];
}

- (void)updateSelectionBar {
    NSInteger count = (NSInteger)self.checkedSessions.count;
    self.selectionBar.hidden = count == 0;
    self.searchPill.hidden = count > 0;
    self.selectionCount.stringValue = count == 1 ? ASTR(@"1 selected")
        : [NSString stringWithFormat:ASTR(@"%ld selected"), (long)count];
}

- (void)endSelection:(id)sender {
    (void)sender;
    [self.checkedSessions removeAllObjects];
    [self updateSelectionBar];
    for (NSView* view in self.listStack.arrangedSubviews)
        if ([view isKindOfClass:AscoltoCallCardView.class]) ((AscoltoCallCardView*)view).checked = NO;
}

/* Escape leaves the selection, like the board's other transient states. */
- (void)cancelOperation:(id)sender {
    if (self.checkedSessions.count && !self.selected) [self endSelection:sender];
}

/* One confirmation, then each call goes to the Trash in turn. Calls that could
 * not be moved stay checked so the selection shows what is left. */
- (void)deleteCheckedCalls:(NSArray<AscoltoCallRecord*>*)calls {
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    __weak AscoltoCallsViewController* weakSelf = self;
    __block NSUInteger index = 0;
    NSMutableOrderedSet<NSNumber*>* failed = [NSMutableOrderedSet orderedSet];
    __block void (^next)(void);
    void (^step)(void) = ^{
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf) return;
        if (index >= calls.count) {
            strongSelf.checkedSessions = failed;
            [strongSelf updateSelectionBar];
            if (failed.count) strongSelf.selectionCount.stringValue =
                [NSString stringWithFormat:ASTR(@"%ld could not be moved to the Trash"), (long)failed.count];
            [strongSelf reload];
            next = nil;
            return;
        }
        AscoltoCallRecord* call = calls[index++];
        if ([strongSelf isRecordingCall:call]) { next(); return; }
        AscoltoDeleteCall(config, call.sessionID, ^(BOOL deleted, NSArray<NSString*>* trashedPaths) {
            (void)trashedPaths;
            if (!deleted) [failed addObject:@(call.sessionID)];
            if (next) next();
        });
    };
    next = step;
    next();
}

#pragma mark - List context menu

/* The list card's quick actions, in the detail header's order. Rename opens the
 * call with its title already in edit; delete confirms over the list. */
- (NSMenu*)contextMenuForCall:(AscoltoCallRecord*)call {
    if (!call) return nil;
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    NSMenuItem* (^item)(NSString*, SEL, NSString*) = ^NSMenuItem*(NSString* title, SEL action, NSString* identifier) {
        NSMenuItem* entry = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
        entry.target = self;
        entry.representedObject = call;
        entry.identifier = identifier;
        entry.enabled = YES;
        [menu addItem:entry];
        return entry;
    };
    item(ASTR(@"Open"), @selector(openFromMenu:), @"listOpen");
    item(ASTR(@"Rename"), @selector(renameFromMenu:), @"listRename");
    if (call.folderPath.length) item(ASTR(@"Show in Finder"), @selector(revealFromMenu:), @"listShowInFinder");
    if (![self isRecordingCall:call]) {
        [menu addItem:[NSMenuItem separatorItem]];
        item([ASTR(@"Delete") stringByAppendingString:@"…"], @selector(confirmDelete:), @"listDelete");
    }
    return menu;
}

- (void)openFromMenu:(NSMenuItem*)sender {
    AscoltoCallRecord* call = sender.representedObject;
    if (call) [self selectCall:call];
}

- (void)renameFromMenu:(NSMenuItem*)sender {
    AscoltoCallRecord* call = sender.representedObject;
    if (!call) return;
    if (!self.selected || self.selected.sessionID != call.sessionID) [self selectCall:call];
    [self beginRename:nil];
}

- (void)revealFromMenu:(NSMenuItem*)sender {
    AscoltoCallRecord* call = sender.representedObject;
    if (call.folderPath.length && self.openPath) self.openPath(call.folderPath);
}

/* Destructive actions confirm over the whole window, as on the board. */
- (void)confirmDelete:(id)sender {
    NSArray<AscoltoCallRecord*>* many = [sender isEqual:self.selectionDelete] ? [self checkedCalls] : nil;
    AscoltoCallRecord* call = many.count ? many.firstObject
        : [sender isKindOfClass:NSMenuItem.class] && [[sender representedObject] isKindOfClass:AscoltoCallRecord.class]
        ? [sender representedObject] : self.selected;
    if (!call || [self isRecordingCall:call]) return;
    if (self.renaming) { self.renaming = NO; self.titleField = nil; [self renderDetail]; }
    [self dismissDeleteConfirmation];
    self.deleteTarget = call;
    self.deleteTargets = many.count > 1 ? many : nil;
    NSView* host = self.view.window.contentView ?: self.view;
    AscoltoFillView* veil = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    veil.identifier = @"deleteConfirmation";
    veil.fillColor = [AscoltoTheme.ink colorWithAlphaComponent:0.35];
    veil.accessibilityRole = NSAccessibilityGroupRole;
    NSString* question = self.deleteTargets.count > 1
        ? [NSString stringWithFormat:ASTR(@"Delete %ld calls?"), (long)self.deleteTargets.count]
        : [NSString stringWithFormat:ASTR(@"Delete “%@”?"), call.title];
    veil.accessibilityLabel = question;
    veil.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:veil];
    [NSLayoutConstraint activateConstraints:@[
        [veil.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [veil.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [veil.topAnchor constraintEqualToAnchor:host.topAnchor],
        [veil.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
    ]];
    self.deleteOverlay = veil;

    AscoltoFillView* card = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    card.fillColor = AscoltoTheme.card;
    card.cornerRadius = 14;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [veil addSubview:card];

    NSTextField* heading = [AscoltoTheme label:question
                                          font:[AscoltoTheme semiboldFontOfSize:17] color:AscoltoTheme.ink];
    heading.identifier = @"deleteHeading";
    heading.maximumNumberOfLines = 2;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* body = [AscoltoTheme label:ASTR(@"Audio, transcript and summary are moved to the Trash.\nThe call disappears from the list.")
                                       font:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    body.identifier = @"deleteBody";
    body.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableParagraphStyle* bodyStyle = [[NSMutableParagraphStyle alloc] init];
    bodyStyle.lineSpacing = 5;
    body.attributedStringValue = [[NSAttributedString alloc] initWithString:body.stringValue attributes:@{
        NSFontAttributeName: body.font,
        NSForegroundColorAttributeName: body.textColor,
        NSParagraphStyleAttributeName: bodyStyle,
    }];
    NSFont* buttonFont = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    AscoltoButton* cancel = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(cancelDelete:)];
    cancel.identifier = @"deleteCancel";
    AscoltoDestructiveButton* confirm = [AscoltoDestructiveButton title:ASTR(@"Move to Trash") target:self action:@selector(performDelete:)];
    confirm.identifier = @"deleteConfirm";
    confirm.accessibilityLabel = ASTR(@"Move to Trash");
    NSView* gap = [[NSView alloc] initWithFrame:NSZeroRect];
    [gap setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* buttons = [NSStackView stackViewWithViews:@[gap, cancel, confirm]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.alignment = NSLayoutAttributeCenterY;
    buttons.spacing = 12;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:heading];
    [card addSubview:body];
    [card addSubview:buttons];
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:veil.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:veil.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:440],
        [heading.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [heading.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [heading.topAnchor constraintEqualToAnchor:card.topAnchor constant:23],
        [body.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [body.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [body.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:13],
        [buttons.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [buttons.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [buttons.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:32],
        [buttons.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-21],
        [cancel.widthAnchor constraintGreaterThanOrEqualToConstant:94],
        [cancel.heightAnchor constraintEqualToConstant:40],
        [confirm.widthAnchor constraintGreaterThanOrEqualToConstant:ceil([ASTR(@"Move to Trash") sizeWithAttributes:@{NSFontAttributeName: buttonFont}].width) + 44],
        [confirm.heightAnchor constraintEqualToConstant:40],
    ]];
    [self.view.window makeFirstResponder:cancel];
}

- (void)cancelDelete:(id)sender {
    (void)sender;
    [self dismissDeleteConfirmation];
}

- (void)performDelete:(id)sender {
    (void)sender;
    NSArray<AscoltoCallRecord*>* many = self.deleteTargets;
    AscoltoCallRecord* call = self.deleteTarget ?: self.selected;
    [self dismissDeleteConfirmation];
    if (many.count > 1) { [self deleteCheckedCalls:many]; return; }
    if (!call || [self isRecordingCall:call]) return;
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    [self clearActionMessage];
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoDeleteCall(config, call.sessionID, ^(BOOL deleted, NSArray<NSString*>* trashedPaths) {
        (void)trashedPaths;
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL open = strongSelf.selected && strongSelf.selected.sessionID == call.sessionID;
        if (!deleted) {
            /* A card's delete reports on that call, where the retry is. */
            if (!open) [strongSelf selectCall:call];
            strongSelf.actionMessage = ASTR(@"The call could not be moved to the Trash.");
            [strongSelf renderDetail];
            return;
        }
        if (open) [strongSelf back:nil];
        [strongSelf reload];
    });
}

- (NSString*)detailMetaFor:(AscoltoCallRecord*)call {
    NSMutableArray<NSString*>* parts = [NSMutableArray array];
    if (call.started) {
        [parts addObject:ascolto_day_text(call.started, self.mediumDateFormatter)];
        [parts addObject:[self.shortTimeFormatter stringFromDate:call.started]];
    }
    [parts addObject:[call durationText]];
    if (call.participants > 0) {
        NSString* participants = call.participants == 1 ? ASTR(@"1 participant")
            : [NSString stringWithFormat:@"%@ %@", [call participantsText], ASTR(@"participants")];
        [parts addObject:participants];
    }
    NSString* language = self.detail.language.length ? AscoltoLanguageName(self.detail.language).lowercaseString : nil;
    if (language.length) [parts addObject:language];
    NSString* processing = ascolto_processing_text(call);
    if (processing.length) [parts addObject:processing];
    return [parts componentsJoinedByString:@" · "];
}

- (void)loadDetailFor:(AscoltoCallRecord*)call {
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    int64_t sessionID = call.sessionID;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoLoadCallDetailVersion(config, sessionID, self.shownVersion, ^(AscoltoCallDetail* detail) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.selected || strongSelf.selected.sessionID != sessionID) return;
        strongSelf.detail = detail;
        [strongSelf renderDetail];
        [strongSelf revealPendingImage];
    });
}

- (void)selectCall:(AscoltoCallRecord*)record {
    [self dismissDeleteConfirmation];
    [self dismissCloudConfirmation];
    [self dismissSpeakerEditor];
    self.renaming = NO;
    self.titleField = nil;
    [self clearActionMessage];
    self.selected = record;
    self.detail = nil;
    /* The call being recorded opens on the live transcript, not the recap. */
    self.detailTab = [self isRecordingCall:record] ? 1 : 0;
    self.liveTranscriptSignature = nil;
    self.detailPause = nil;
    self.detailStop = nil;
    self.summaryMessage = nil;
    self.translationMode = 1;
    self.shownVersion = 0;
    [self stopPlayer];
    [self renderList];
    [self renderDetail];
    [self loadDetailFor:record];
}

- (void)renderDetail {
    [self dismissSpeakerEditor];
    [self teardownTranscript];
    self.detailPause = nil;
    self.detailStop = nil;
    /* Audio never plays from a tab that has no controls on screen. */
    if (self.detailTab != 1) [self.player pause];
    for (NSView* view in self.detailContainer.subviews.copy) [view removeFromSuperview];
    AscoltoCallRecord* call = self.selected;
    if (!call) return;
    self.detailTabTitles = @[ASTR(@"Recap"), ASTR(@"Transcript"), ASTR(@"Activity")];
    if (self.detailTab < 0 || self.detailTab >= (NSInteger)self.detailTabTitles.count) self.detailTab = 0;
    NSStackView* layout = [[NSStackView alloc] initWithFrame:NSZeroRect];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 0;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.detailContainer addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.detailContainer.leadingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:self.detailContainer.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:self.detailContainer.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:self.detailContainer.bottomAnchor],
        [layout.widthAnchor constraintEqualToAnchor:self.detailContainer.widthAnchor],
    ]];

    NSView* header = [self detailHeaderViewFor:call];
    [layout addArrangedSubview:header];
    [layout.widthAnchor constraintEqualToAnchor:header.widthAnchor].active = YES;

    NSView* main = self.detailTab == 0 ? [self summaryTabFor:call]
                  : self.detailTab == 1 ? [self transcriptTabFor:call]
                  : [self activityTabFor:call];
    NSView* column = [self detailColumnFor:call];
    NSStackView* content = [[NSStackView alloc] initWithFrame:NSZeroRect];
    content.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    content.alignment = NSLayoutAttributeTop;
    content.distribution = NSStackViewDistributionFill;
    content.spacing = 12;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [content addArrangedSubview:main];
    [content addArrangedSubview:column];
    [main setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [main setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [content setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [layout setCustomSpacing:18 afterView:header];
    [layout addArrangedSubview:content];
    [layout.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;
    [main.widthAnchor constraintEqualToAnchor:content.widthAnchor constant:-248].active = YES;
    [main.heightAnchor constraintEqualToAnchor:content.heightAnchor].active = YES;
    [column.heightAnchor constraintEqualToAnchor:content.heightAnchor].active = YES;
    [self addDiagnosticsCopiedView];
    /* The live transcript opens on its newest line, as the panel does. */
    if (self.detailTab == 1 && [self isRecordingCall:call] && self.following) {
        [self.view layoutSubtreeIfNeeded];
        [self scrollToLiveNewest];
    }
}

- (void)changeDetailTab:(NSButton*)sender {
    if (!self.selected) return;
    /* Leaving the title while editing saves it, like Return. */
    if (self.renaming) [self commitRename];
    self.detailTab = sender.tag;
    [self renderDetail];
}

- (void)regenerateSummary:(id)sender {
    (void)sender;
    AscoltoCallRecord* call = self.selected;
    if (!call || self.summaryRunning) return;
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    if (!config.length) { self.summaryMessage = ASTR(@"Select an AI provider and model in Settings to generate summaries."); [self renderDetail]; return; }
    char script[2300], python[2300];
    if (ascolto_ai_worker_paths("ai_providers.py", script, sizeof(script), python, sizeof(python))) {
        self.summaryMessage = ASTR(@"AI summaries are unavailable in this build.");
        [self renderDetail];
        return;
    }
    NSData* input = [NSJSONSerialization dataWithJSONObject:@{@"action": @"recap", @"session_id": @(call.sessionID)} options:0 error:NULL];
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = @[@"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", @"PYTHONDONTWRITEBYTECODE=1", @(python), @"-B", @(script), @"--config", config];
    NSPipe* inPipe = [NSPipe pipe];
    NSPipe* outPipe = [NSPipe pipe];
    task.standardInput = inPipe;
    task.standardOutput = outPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    self.summaryTask = task;
    self.summaryRunning = YES;
    self.summaryMessage = nil;
    [self renderDetail];
    __weak AscoltoCallsViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData* output = nil;
        @try {
            if ([task launchAndReturnError:NULL]) {
                [inPipe.fileHandleForWriting writeData:input];
                [inPipe.fileHandleForWriting closeFile];
                output = [outPipe.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
            }
        } @catch (NSException* exception) {
            (void)exception;
        }
        NSDictionary* result = output ? [NSJSONSerialization JSONObjectWithData:output options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf || strongSelf.summaryTask != task) return;
            strongSelf.summaryTask = nil;
            strongSelf.summaryRunning = NO;
            if ([result[@"ok"] boolValue]) {
                strongSelf.summaryMessage = ASTR(@"The summary was updated.");
                [strongSelf reload];
            } else {
                strongSelf.summaryMessage = result[@"message"] ?: ASTR(@"AI summaries are unavailable in this build.");
            }
            [strongSelf renderDetail];
        });
    });
}

- (NSString*)callDiagnosticsFor:(AscoltoCallRecord*)call {
    NSDateFormatter* iso = [NSDateFormatter new];
    iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    [lines addObject:@"Ascolto call diagnostics"];
    [lines addObject:[NSString stringWithFormat:@"Session: %lld", (long long)call.sessionID]];
    [lines addObject:[NSString stringWithFormat:@"Started: %@", call.started ? [iso stringFromDate:call.started] : @"unavailable"]];
    [lines addObject:[NSString stringWithFormat:@"Ended: %@", call.ended ? [iso stringFromDate:call.ended] : @"unavailable"]];
    NSInteger seconds = call.started && call.ended ? MAX(0, (NSInteger)llround([call.ended timeIntervalSinceDate:call.started])) : 0;
    [lines addObject:[NSString stringWithFormat:@"Duration: %ld s", (long)seconds]];
    [lines addObject:[NSString stringWithFormat:@"State: %@", call.machineState ?: @"unknown"]];
    [lines addObject:[NSString stringWithFormat:@"Language: %@", self.detail.language.length ? self.detail.language : @"unknown"]];
    [lines addObject:[NSString stringWithFormat:@"Transcription model: %@", self.detail.transcriptionModelID.length ? self.detail.transcriptionModelID : @"unknown"]];
    [lines addObject:[NSString stringWithFormat:@"Participants: %ld", (long)call.participants]];
    [lines addObject:[NSString stringWithFormat:@"Turns: %ld", (long)(self.detail ? self.detail.turnCount : 0)]];
    [lines addObject:[NSString stringWithFormat:@"Transcript: %@", ascolto_file_exists(call.transcriptPath) ? @"present" : @"absent"]];
    [lines addObject:[NSString stringWithFormat:@"Summary: %@", ascolto_file_exists(call.recapPath) ? @"present" : @"absent"]];
    [lines addObject:[NSString stringWithFormat:@"Live translation: %@", ascolto_file_exists(call.translationPath) ? @"present" : @"absent"]];
    BOOL audio = [self hasKeptAudio];
    [lines addObject:[NSString stringWithFormat:@"Audio kept: %@", audio ? @"yes" : @"no"]];
    [lines addObject:[NSString stringWithFormat:@"Generated: %@", [iso stringFromDate:NSDate.date]]];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)copyCallDiagnostics:(id)sender {
    (void)sender;
    AscoltoCallRecord* call = self.selected;
    if (!call) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:[self callDiagnosticsFor:call] forType:NSPasteboardTypeString];
    self.diagnosticsCopiedAt = NSDate.date;
    [self.diagnosticsCopiedTimer invalidate];
    __weak AscoltoCallsViewController* weakSelf = self;
    self.diagnosticsCopiedTimer = [NSTimer scheduledTimerWithTimeInterval:3 repeats:NO block:^(NSTimer* timer) {
        (void)timer;
        AscoltoCallsViewController* owner = weakSelf;
        if (!owner) return;
        owner.diagnosticsCopiedAt = nil;
        owner.diagnosticsCopiedTimer = nil;
        [owner renderDetail];
    }];
    [self renderDetail];
}

/* Quiet confirmation beside the header button; it removes itself. */
- (void)addDiagnosticsCopiedView {
    if (!self.diagnosticsCopiedAt || -[self.diagnosticsCopiedAt timeIntervalSinceNow] >= 3) return;
    AscoltoFillView* pill = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    pill.identifier = @"diagnosticsCopied";
    pill.fillColor = AscoltoTheme.card;
    pill.borderColor = AscoltoTheme.rule;
    pill.borderWidth = 1;
    pill.cornerRadius = 9;
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* label = [AscoltoTheme label:ASTR(@"Diagnostics copied") font:[AscoltoTheme captionFont] color:AscoltoTheme.ink];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:label];
    [self.detailContainer addSubview:pill];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:10],
        [label.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-10],
        [label.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
        [pill.heightAnchor constraintEqualToConstant:28],
        [pill.trailingAnchor constraintEqualToAnchor:self.detailContainer.trailingAnchor constant:-2],
        [pill.topAnchor constraintEqualToAnchor:self.detailContainer.topAnchor constant:74],
    ]];
}

- (void)back:(id)sender {
    (void)sender;
    [self stopPlayer];
    [self teardownTranscript];
    [self dismissDeleteConfirmation];
    [self dismissCloudConfirmation];
    self.renaming = NO;
    self.titleField = nil;
    [self clearActionMessage];
    self.selected = nil;
    self.detail = nil;
    self.detailPause = nil;
    self.detailStop = nil;
    self.liveTranscriptSignature = nil;
    self.summaryMessage = nil;
    [self renderList];
}

#pragma mark - Local re-transcription

/* The choice board: model, precision (only the Nemotron family) and language.
 * Queueing never changes the saved model for future calls and never deletes
 * the previous transcript or the original audio. */
- (void)retranscriptionInstalledSnapshot:(ascolto_local_models_snapshot_t*)snapshot {
    memset(snapshot, 0, sizeof(*snapshot));
    ascolto_local_models_snapshot(self.localModels, snapshot);
    if (self.localModelsFixture.length == sizeof(*snapshot)) memcpy(snapshot, self.localModelsFixture.bytes, sizeof(*snapshot));
}

- (NSStackView*)retranscriptionRow:(NSString*)label control:(NSView*)control {
    NSTextField* text = [AscoltoTheme label:label font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    [text.widthAnchor constraintEqualToConstant:78].active = YES;
    [text setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* row = [NSStackView stackViewWithViews:@[text, control]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 12;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [control setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [control.heightAnchor constraintEqualToConstant:28].active = YES;
    return row;
}

- (void)presentRetranscriptionForSession:(int64_t)sessionID language:(NSString*)language
                                    window:(NSWindow*)window
                              completion:(void (^)(BOOL queued, NSString* message))completion {
    /* Recovery can start on Advanced > Activity before the Call page was ever
     * built, so the caller names the window the sheet belongs to. */
    if (!window) window = self.view.window ?: NSApp.mainWindow ?: NSApp.keyWindow;
    if (!window || self.retranscriptionSheet || sessionID <= 0 || self.transcriptionPreparation) return;

    ascolto_local_models_snapshot_t snapshot;
    [self retranscriptionInstalledSnapshot:&snapshot];

    NSPanel* panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 488, 334)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.identifier = @"retranscriptionSheet";
    panel.titleVisibility = NSWindowTitleHidden;
    panel.titlebarAppearsTransparent = YES;
    panel.backgroundColor = NSColor.clearColor;
    panel.opaque = NO;
    panel.hasShadow = YES;

    AscoltoFillView* content = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 488, 334)];
    content.fillColor = AscoltoTheme.card;
    content.borderColor = AscoltoTheme.rule;
    content.borderWidth = 1;
    content.cornerRadius = 16;
    content.topLeftOrigin = YES;
    panel.contentView = content;

    NSTextField* title = [AscoltoTheme label:ASTR(@"Retranscribe on this Mac") font:[NSFont systemFontOfSize:17 weight:NSFontWeightSemibold] color:AscoltoTheme.ink];
    title.frame = NSMakeRect(28, 22, 432, 24);
    [content addSubview:title];

    NSTextField* body = [[NSTextField alloc] initWithFrame:NSMakeRect(28, 56, 380, 46)];
    body.bezeled = NO;
    body.bordered = NO;
    body.drawsBackground = NO;
    body.editable = NO;
    body.selectable = NO;
    body.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    body.textColor = AscoltoTheme.muted;
    body.stringValue = ASTR(@"The new transcription joins the queue. The previous one and the original audio are kept. This choice does not change the model for future calls.");
    /* Corrections stay with the version they were made on. */
    NSInteger corrections = self.selected.sessionID == sessionID ? self.detail.correctionCount : 0;
    if (corrections > 0) {
        body.identifier = @"retranscribeBody";
        NSString* note = corrections == 1
            ? ASTR(@"Your correction stays in the current version; the new one starts from the model's text.")
            : [NSString stringWithFormat:ASTR(@"Your %ld corrections stay in the current version; the new one starts from the model's text."), (long)corrections];
        body.stringValue = [NSString stringWithFormat:@"%@ %@", body.stringValue, note];
        body.frame = NSMakeRect(28, 52, 432, 70);
    }
    body.cell.wraps = YES;
    body.cell.usesSingleLineMode = NO;
    [content addSubview:body];

    NSPopUpButton* models = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(140, 126, 320, 28) pullsDown:NO];
    models.identifier = @"retranscribeModel";
    models.accessibilityLabel = ASTR(@"Model");
    NSMenuItem* nemotron = nil;
    for (int index = 0; index < ASCOLTO_LOCAL_MODEL_COUNT; index++) {
        const ascolto_model_snapshot_t* model = &snapshot.models[index];
        if (!model->id[0] || (model->state != ASCOLTO_MODEL_INCLUDED && model->state != ASCOLTO_MODEL_READY)) continue;
        int bits = ascolto_nemotron_bits(model->id);
        NSMenuItem* item = nil;
        if (bits) {
            if (!nemotron) {
                [models addItemWithTitle:ASTR(@"Nemotron 3.5 Transcribe")];
                nemotron = models.lastItem;
                nemotron.representedObject = @(model->id);
            }
            item = nemotron;
        } else {
            [models addItemWithTitle:@(model->name)];
            item = models.lastItem;
            item.representedObject = @(model->id);
        }
        /* The grouped Nemotron item carries the saved variant, not whichever
         * package was listed first. */
        if (!strcmp(model->id, snapshot.selected)) {
            item.representedObject = @(model->id);
            [models selectItem:item];
        }
    }
    if (models.numberOfItems && models.indexOfSelectedItem < 0) [models selectItemAtIndex:0];
    [content addSubview:models];

    int installedBits = 0, initialBits = 0;
    for (int index = 0; index < ASCOLTO_LOCAL_MODEL_COUNT; index++) {
        const ascolto_model_snapshot_t* model = &snapshot.models[index];
        if (model->state != ASCOLTO_MODEL_INCLUDED && model->state != ASCOLTO_MODEL_READY) continue;
        int bits = ascolto_nemotron_bits(model->id);
        if (!bits) continue;
        installedBits |= bits;
        if (!initialBits) initialBits = bits;
    }
    if (nemotron && [nemotron.representedObject isKindOfClass:NSString.class])
        initialBits = ascolto_nemotron_bits([nemotron.representedObject UTF8String]) ?: initialBits;
    AscoltoPrecisionSelector* precision = [[AscoltoPrecisionSelector alloc] initWithBits:installedBits target:self action:@selector(retranscriptionPrecisionClicked:)];
    precision.frame = NSMakeRect(140, 166, 130, 28);
    precision.accessibilityLabel = ASTR(@"Precision");
    precision.installedBits = installedBits;
    if (initialBits) precision.selectedBits = initialBits;
    [content addSubview:precision];

    NSTextField* modelLabel = [AscoltoTheme label:ASTR(@"Model") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    modelLabel.frame = NSMakeRect(28, 130, 100, 18);
    [content addSubview:modelLabel];
    NSTextField* precisionLabel = [AscoltoTheme label:ASTR(@"Precision") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    precisionLabel.frame = NSMakeRect(28, 170, 100, 18);
    [content addSubview:precisionLabel];

    NSPopUpButton* languages = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(140, 206, 320, 28) pullsDown:NO];
    languages.identifier = @"retranscribeLanguage";
    languages.accessibilityLabel = ASTR(@"Language");
    NSMenu* languageMenu = self.localLanguageMenu ? self.localLanguageMenu() : nil;
    for (NSMenuItem* source in languageMenu.itemArray)
        if ([source.representedObject isKindOfClass:NSString.class]) {
            [languages addItemWithTitle:source.title];
            languages.lastItem.representedObject = [source.representedObject copy];
        }
    if (!languages.numberOfItems) {
        [languages addItemWithTitle:AscoltoLanguageName(@"auto")];
        languages.lastItem.representedObject = @"auto";
    }
    NSString* wanted = language.length ? language : @"auto";
    NSMenuItem* matched = nil;
    for (NSMenuItem* item in languages.itemArray)
        if ([item.representedObject isEqual:wanted]) { matched = item; break; }
    if (!matched && language.length && ![language isEqual:@"Unknown"]) {
        [languages addItemWithTitle:AscoltoLanguageName(language)];
        languages.lastItem.representedObject = language;
        matched = languages.lastItem;
    }
    [languages selectItem:matched ?: languages.itemArray.firstObject];
    [content addSubview:languages];

    NSTextField* languageLabel = [AscoltoTheme label:ASTR(@"Language") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    languageLabel.frame = NSMakeRect(28, 210, 100, 18);
    [content addSubview:languageLabel];

    NSTextField* empty = [[NSTextField alloc] initWithFrame:NSMakeRect(28, 250, 432, 34)];
    empty.bezeled = NO;
    empty.bordered = NO;
    empty.drawsBackground = NO;
    empty.editable = NO;
    empty.selectable = NO;
    empty.font = [AscoltoTheme captionFont];
    empty.textColor = AscoltoTheme.muted;
    empty.stringValue = ASTR(@"No installed model is ready. Open Manage models to install or verify a model.");
    empty.cell.wraps = YES;
    empty.hidden = models.numberOfItems > 0;
    [content addSubview:empty];

    NSButton* manage = [NSButton buttonWithTitle:ASTR(@"Manage models") target:self action:@selector(retranscriptionManageModels:)];
    manage.bordered = NO;
    manage.focusRingType = NSFocusRingTypeNone;
    manage.identifier = @"retranscribeManage";
    manage.accessibilityLabel = ASTR(@"Manage models");
    manage.frame = NSMakeRect(28, 274, 170, 32);
    manage.alignment = NSTextAlignmentLeft;
    manage.attributedTitle = [[NSAttributedString alloc] initWithString:ASTR(@"Manage models") attributes:@{
        NSFontAttributeName: [AscoltoTheme mediumFontOfSize:13], NSForegroundColorAttributeName: AscoltoTheme.ink}];
    [content addSubview:manage];
    AscoltoButton* cancel = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(retranscriptionCancel:)];
    cancel.identifier = @"retranscribeCancel";
    cancel.accessibilityLabel = ASTR(@"Cancel");
    cancel.frame = NSMakeRect(249, 274, 100, 32);
    [content addSubview:cancel];
    AscoltoButton* confirm = [AscoltoButton title:ASTR(@"Retranscribe") style:AscoltoButtonStylePrimary target:self action:@selector(retranscriptionConfirm:)];
    confirm.identifier = @"retranscribeConfirm";
    confirm.accessibilityLabel = ASTR(@"Retranscribe");
    confirm.enabled = models.numberOfItems > 0;
    confirm.frame = NSMakeRect(360, 274, 100, 32);
    [content addSubview:confirm];

    self.retranscriptionSheet = panel;
    self.retranscriptionModels = models;
    self.retranscriptionPrecision = precision;
    self.retranscriptionLanguages = languages;
    self.retranscriptionPrecisionLabel = precisionLabel;
    self.retranscriptionLanguageLabel = languageLabel;
    self.retranscriptionConfirm = confirm;
    self.retranscriptionSession = sessionID;
    self.retranscriptionCompletion = completion;
    /* Wire the controls only now so their initial selection does not count as
     * a user change. */
    models.target = self;
    models.action = @selector(retranscriptionModelChanged:);
    [self retranscriptionModelChanged:nil];
    [window beginSheet:panel completionHandler:nil];
}

- (void)retranscriptionModelChanged:(id)sender {
    (void)sender;
    NSMenuItem* item = self.retranscriptionModels.selectedItem;
    int bits = ascolto_nemotron_bits([item.representedObject isKindOfClass:NSString.class] ? [item.representedObject UTF8String] : NULL);
    self.retranscriptionPrecision.hidden = bits == 0;
    if (bits) self.retranscriptionPrecision.selectedBits = bits;
    /* The precision row only exists for the Nemotron family; without it the
     * language row takes its place. */
    self.retranscriptionPrecisionLabel.hidden = bits == 0;
    self.retranscriptionLanguages.frame = NSMakeRect(140, bits ? 206 : 166, 320, 28);
    self.retranscriptionLanguageLabel.frame = NSMakeRect(28, bits ? 210 : 170, 100, 18);
}

- (void)retranscriptionPrecisionClicked:(AscoltoSegmentButton*)sender {
    NSMenuItem* item = self.retranscriptionModels.selectedItem;
    if (!ascolto_nemotron_bits([item.representedObject isKindOfClass:NSString.class] ? [item.representedObject UTF8String] : NULL)) return;
    if (!sender.enabled || !(self.retranscriptionPrecision.installedBits & sender.tag)) return;
    self.retranscriptionPrecision.selectedBits = sender.tag;
    item.representedObject = @(ascolto_nemotron_id((int)sender.tag));
}

- (void)closeRetranscriptionSheet {
    NSPanel* panel = self.retranscriptionSheet;
    if (panel) [panel.sheetParent endSheet:panel];
    self.retranscriptionSheet = nil;
    self.retranscriptionModels = nil;
    self.retranscriptionPrecision = nil;
    self.retranscriptionPrecisionLabel = nil;
    self.retranscriptionLanguages = nil;
    self.retranscriptionLanguageLabel = nil;
    self.retranscriptionConfirm = nil;
    self.retranscriptionSession = 0;
}

- (void)cloudSelectionCleared {
    self.cloudSessionID = 0;
    self.cloudProviderCode = nil;
    self.cloudModelID = nil;
}

- (void)retranscriptionCancel:(id)sender {
    (void)sender;
    self.retranscriptionCompletion = nil;
    [self closeRetranscriptionSheet];
}

- (void)retranscriptionManageModels:(id)sender {
    (void)sender;
    self.retranscriptionCompletion = nil;
    [self closeRetranscriptionSheet];
    if (self.manageTranscriptionModels) self.manageTranscriptionModels();
}

- (void)retranscriptionConfirm:(id)sender {
    (void)sender;
    NSMenuItem* item = self.retranscriptionModels.selectedItem;
    NSString* model = nil;
    if (!self.retranscriptionPrecision.hidden) {
        model = @(ascolto_nemotron_id((int)self.retranscriptionPrecision.selectedBits));
    } else if ([item.representedObject isKindOfClass:NSString.class]) {
        model = item.representedObject;
    }
    NSString* language = [self.retranscriptionLanguages.selectedItem.representedObject isKindOfClass:NSString.class]
        ? self.retranscriptionLanguages.selectedItem.representedObject : @"auto";
    int64_t sessionID = self.retranscriptionSession;
    if (!model.length || sessionID <= 0) return;
    ascolto_local_models_snapshot_t snapshot;
    [self retranscriptionInstalledSnapshot:&snapshot];
    NSData* catalog = [NSData dataWithBytes:&snapshot length:sizeof(snapshot)];
    void (^completion)(BOOL, NSString*) = self.retranscriptionCompletion;
    [self closeRetranscriptionSheet];
    [self startRetranscriptionForSession:sessionID model:model language:language catalog:catalog completion:completion];
}

- (NSString*)retranscriptionFailureText:(NSString*)code {
    if ([code isEqual:@"decode_failed"]) return ASTR(@"Audio not prepared. The previous transcript is preserved.");
    if ([code isEqual:@"source_audio_missing"]) return ASTR(@"Saved audio is unavailable. The previous transcript is preserved.");
    if ([code isEqual:@"source_audio_not_stereo"]) return ASTR(@"The saved audio is not stereo. The previous transcript is preserved.");
    if ([code isEqual:@"source_busy"]) return ASTR(@"This call is still being processed. Try again when it finishes.");
    if ([code isEqual:@"already_queued"]) return ASTR(@"This transcription is already in the queue.");
    if ([code isEqual:@"source_unsupported"]) return ASTR(@"Local re-transcription requires a stereo M4A archive.");
    if ([code isEqual:@"source_unavailable"]) return ASTR(@"This call is no longer available.");
    if ([code isEqual:@"model_unavailable"]) return ASTR(@"The selected model is no longer ready. Check Manage models.");
    if ([code isEqual:@"invalid_language"]) return ASTR(@"This language is unavailable. Choose another one.");
    if ([code isEqual:@"cancelled"]) return ASTR(@"Preparation was cancelled. The previous files are preserved.");
    return ASTR(@"The transcription could not be queued. Check the archive and free space.");
}

/* Audio preparation decodes the saved M4A off the main thread. Only the commit
 * is atomic in the archive; a discarded preparation leaves no rows behind. */
- (void)startRetranscriptionForSession:(int64_t)sessionID model:(NSString*)model
                              language:(NSString*)language catalog:(NSData*)catalog
                            completion:(void (^)(BOOL queued, NSString* message))completion {
    if (self.transcriptionPreparation) return;
    AscoltoRetranscriptionPreparation* preparation = [[AscoltoRetranscriptionPreparation alloc] init];
    self.transcriptionPreparation = preparation;
    self.preparingTranscriptionSession = sessionID;
    self.transcriptionFailure = nil;
    self.transcriptionFailureSession = 0;
    if (self.selected.sessionID == sessionID) [self renderDetail];
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    NSData* copiedCatalog = [catalog copy];
    __weak AscoltoCallsViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char error[128] = {0};
        int64_t job = 0;
        int result = ascolto_retranscribe_enqueue(config.UTF8String,
            (const ascolto_local_models_snapshot_t*)copiedCatalog.bytes, sessionID,
            model.UTF8String, language.UTF8String, retranscriptionCancelled,
            (__bridge void*)preparation, &job, error, sizeof(error));
        NSString* code = @(error);
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoCallsViewController* owner = weakSelf;
            if (!owner || owner.transcriptionPreparation != preparation) return;
            owner.transcriptionPreparation = nil;
            owner.preparingTranscriptionSession = 0;
            NSString* message = result ? [owner retranscriptionFailureText:code]
                                       : ASTR(@"The new transcription was added to the queue.");
            if (result) {
                owner.transcriptionFailure = message;
                owner.transcriptionFailureSession = sessionID;
            }
            if (completion) completion(result == 0, message);
            if (owner.selected && owner.selected.sessionID == sessionID) [owner loadDetailFor:owner.selected];
            [owner renderDetail];
        });
    });
}

- (void)retranscribeSelectedCall:(id)sender {
    (void)sender;
    AscoltoCallRecord* call = self.selected;
    if (!call || !self.detail.canRetranscribe) return;
    NSString* language = self.detail.localTranscriptionLanguage.length
        ? self.detail.localTranscriptionLanguage : self.detail.language;
    [self presentRetranscriptionForSession:call.sessionID language:language
                                     window:self.view.window completion:nil];
}

- (void)openFolder:(id)sender {
    (void)sender;
    if (self.selected.folderPath.length && self.openPath) self.openPath(self.selected.folderPath);
}

#pragma mark - Folder import

- (void)updateImportBusyState {
    if (!self.importButton) return;
    BOOL busy = self.importing;
    self.importButton.enabled = !busy;
    NSString* wantedTitle = busy ? ASTR(@"Importing…") : ASTR(@"Import folder…");
    if (![self.importButton.title isEqual:wantedTitle]) self.importButton.title = wantedTitle;
    self.importButton.toolTip = ASTR(@"Import folder…");
    self.importButton.accessibilityLabel = ASTR(@"Import folder…");
    self.importProgress.hidden = !busy;
    if (busy) [self.importProgress startAnimation:nil];
    else [self.importProgress stopAnimation:nil];
}

- (void)importFolderPressed:(id)sender {
    (void)sender;
    if (self.importing) return;
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.canCreateDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.prompt = ASTR(@"Import");
    panel.message = ASTR(@"Choose a folder containing Ascolto calls to import. Existing files keep their current paths.");
    __weak AscoltoCallsViewController* weakSelf = self;
    void (^handle)(NSModalResponse) = ^(NSModalResponse result) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || result != NSModalResponseOK || !panel.URL.path.length) return;
        [strongSelf importFolderAtPath:panel.URL.path];
    };
    if (self.view.window) [panel beginSheetModalForWindow:self.view.window completionHandler:handle];
    else [panel beginWithCompletionHandler:handle];
}

- (void)importFolderAtPath:(NSString*)folderPath {
    if (self.importing || !folderPath.length) return;
    NSString* config = self.snapshot ? self.snapshot()[@"configPath"] : nil;
    if (!config.length) {
        [self presentImportSummary:nil errorMessage:ASTR(@"Import is unavailable because no configuration is loaded.")];
        return;
    }
    self.importing = YES;
    [self updateImportBusyState];
    __weak AscoltoCallsViewController* weakSelf = self;
    if (self.importFolderHandler) {
        self.importFolderHandler([folderPath copy], [config copy], ^(NSDictionary* summary, NSString* errorMessage) {
            dispatch_async(dispatch_get_main_queue(), ^{
                AscoltoCallsViewController* strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.importing) return;
                [strongSelf completeImportWithSummary:summary errorMessage:errorMessage];
            });
        });
        return;
    }
    char script[2300], python[2300];
    if (ascolto_ai_worker_paths("ascolto_runtime.py", script, sizeof(script), python, sizeof(python))) {
        self.importing = NO;
        [self updateImportBusyState];
        [self presentImportSummary:nil errorMessage:ASTR(@"The import worker is missing. Rebuild the app bundle.")];
        return;
    }
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = @[@"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                       @"PYTHONDONTWRITEBYTECODE=1",
                       @(python), @"-B", @(script),
                       @"import-folder",
                       @"--config", config,
                       @"--folder", folderPath];
    NSPipe* outPipe = [NSPipe pipe];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = outPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    self.importTask = task;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData* output = nil;
        @try {
            if ([task launchAndReturnError:NULL]) {
                output = [outPipe.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
            }
        } @catch (NSException* exception) {
            (void)exception;
        }
        NSDictionary* payload = output ? [NSJSONSerialization JSONObjectWithData:output options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf || strongSelf.importTask != task) return;
            strongSelf.importTask = nil;
            if ([payload[@"ok"] boolValue] && [payload[@"result"] isKindOfClass:NSDictionary.class]) {
                [strongSelf completeImportWithSummary:payload[@"result"] errorMessage:nil];
                return;
            }
            NSString* message = [payload[@"message"] isKindOfClass:NSString.class] ? payload[@"message"] : nil;
            [strongSelf completeImportWithSummary:nil
                                     errorMessage:message.length ? message : ASTR(@"The folder import could not be completed.")];
        });
    });
}

- (void)completeImportWithSummary:(NSDictionary*)summary errorMessage:(NSString*)errorMessage {
    self.importing = NO;
    [self updateImportBusyState];
    if (summary) [self reload];
    [self presentImportSummary:summary errorMessage:errorMessage];
}

- (void)presentImportSummary:(NSDictionary*)summary errorMessage:(NSString*)errorMessage {
    if (self.importSummarySheet) {
        [self.importSummarySheet.sheetParent endSheet:self.importSummarySheet];
        self.importSummarySheet = nil;
    }
    NSWindow* window = self.view.window;
    if (!window) return;

    NSArray* failed = summary && [summary[@"failed"] isKindOfClass:NSArray.class] ? summary[@"failed"] : @[];
    NSArray* warnings = summary && [summary[@"warnings"] isKindOfClass:NSArray.class] ? summary[@"warnings"] : @[];
    NSInteger imported = [summary[@"imported"] integerValue];
    NSInteger alreadyPresent = [summary[@"already_present"] integerValue];

    NSMutableString* details = [NSMutableString string];
    for (NSDictionary* entry in failed) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString* path = [entry[@"path"] description] ?: @"";
        NSString* reason = [entry[@"reason"] description] ?: @"";
        /* The worker reports reasons in English; the known one reads in the UI language. */
        if ([reason isEqualToString:@"changed since import; needs reconciliation"])
            reason = ASTR(@"Changed since it was imported; the saved call was not overwritten.");
        if (details.length) [details appendString:@"\n"];
        [details appendFormat:@"%@\n  %@", path, reason];
    }
    if (warnings.count) {
        if (details.length) [details appendString:@"\n\n"];
        [details appendString:ASTR(@"Audio files not found (transcripts imported)")];
        for (NSDictionary* entry in warnings) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString* path = [entry[@"path"] description] ?: @"";
            NSString* audio = [entry[@"audio_path"] description] ?: @"";
            [details appendFormat:@"\n%@\n  %@", path, audio];
        }
    }

    BOOL showDetails = details.length > 0;
    BOOL showEmptyNote = summary && !showDetails && imported == 0 && alreadyPresent == 0;
    CGFloat height = showDetails ? 344 : (showEmptyNote ? 186 : 164);

    NSPanel* panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 520, height)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.identifier = @"importSummarySheet";
    panel.titleVisibility = NSWindowTitleHidden;
    panel.titlebarAppearsTransparent = YES;
    panel.backgroundColor = NSColor.clearColor;
    panel.opaque = NO;
    panel.hasShadow = YES;

    AscoltoFillView* content = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(0, 0, 520, height)];
    content.fillColor = AscoltoTheme.card;
    content.borderColor = AscoltoTheme.rule;
    content.borderWidth = 1;
    content.cornerRadius = 16;
    content.topLeftOrigin = YES;
    panel.contentView = content;

    NSString* headingText = summary ? ASTR(@"Folder import completed") : ASTR(@"Import failed");
    NSTextField* heading = [AscoltoTheme label:headingText
                                          font:[NSFont systemFontOfSize:17 weight:NSFontWeightSemibold]
                                         color:AscoltoTheme.ink];
    heading.frame = NSMakeRect(28, 22, 464, 24);
    [content addSubview:heading];

    NSString* summaryText = summary
        ? [NSString stringWithFormat:ASTR(@"Imported: %ld · Already present: %ld · Failed: %ld"),
           (long)imported, (long)alreadyPresent, (long)failed.count]
        : (errorMessage.length ? errorMessage : ASTR(@"The folder import could not be completed."));
    NSTextField* body = [[NSTextField alloc] initWithFrame:NSMakeRect(28, 56, 464, 42)];
    body.identifier = @"importSummaryMessage";
    body.bezeled = NO;
    body.bordered = NO;
    body.drawsBackground = NO;
    body.editable = NO;
    body.selectable = YES;
    body.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
    body.textColor = AscoltoTheme.ink;
    body.stringValue = summaryText;
    body.cell.wraps = YES;
    body.cell.usesSingleLineMode = NO;
    [content addSubview:body];

    if (showEmptyNote) {
        NSTextField* emptyNote = [AscoltoTheme label:ASTR(@"No Ascolto call transcripts were found in this folder.")
                                                font:[AscoltoTheme captionFont]
                                               color:AscoltoTheme.muted];
        emptyNote.frame = NSMakeRect(28, 96, 464, 20);
        [content addSubview:emptyNote];
    }

    if (showDetails) {
        NSString* sectionTitle = failed.count ? ASTR(@"Failed files") : ASTR(@"Audio files not found (transcripts imported)");
        NSTextField* detailsLabel = [AscoltoTheme label:sectionTitle
                                                   font:[AscoltoTheme captionFont]
                                                  color:AscoltoTheme.muted];
        detailsLabel.frame = NSMakeRect(28, 102, 464, 18);
        [content addSubview:detailsLabel];

        AscoltoFillView* box = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(28, 124, 464, 148)];
        box.fillColor = AscoltoTheme.field;
        box.borderColor = AscoltoTheme.rule;
        box.borderWidth = 1;
        box.cornerRadius = 10;
        box.topLeftOrigin = YES;
        [content addSubview:box];

        NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(1, 1, 462, 146)];
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;
        scroll.drawsBackground = NO;
        scroll.borderType = NSNoBorder;
        NSTextView* textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 446, 146)];
        textView.identifier = @"importFailedDetails";
        textView.editable = NO;
        textView.selectable = YES;
        textView.drawsBackground = NO;
        textView.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
        textView.textColor = AscoltoTheme.ink;
        textView.textContainerInset = NSMakeSize(8, 8);
        textView.verticallyResizable = YES;
        textView.horizontallyResizable = NO;
        textView.autoresizingMask = NSViewWidthSizable;
        textView.textContainer.widthTracksTextView = YES;
        textView.string = details;
        scroll.documentView = textView;
        [box addSubview:scroll];
    }

    AscoltoButton* closeButton = [AscoltoButton title:ASTR(@"Done")
                                                style:AscoltoButtonStylePrimary
                                               target:self
                                               action:@selector(closeImportSummarySheet:)];
    closeButton.identifier = @"importSummaryClose";
    closeButton.accessibilityLabel = ASTR(@"Done");
    closeButton.frame = NSMakeRect(392, height - 56, 100, 32);
    [content addSubview:closeButton];

    self.importSummarySheet = panel;
    [window beginSheet:panel completionHandler:nil];
}

- (void)closeImportSummarySheet:(id)sender {
    (void)sender;
    NSPanel* panel = self.importSummarySheet;
    if (panel) [panel.sheetParent endSheet:panel];
    self.importSummarySheet = nil;
}

#include "calls_transcript_edits.inc"

@end
