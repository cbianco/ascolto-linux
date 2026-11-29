#import <Cocoa/Cocoa.h>

/* Design tokens from the approved FigCraft boards (redesign proposal and UI v2).
 * Light values are the board values; dark values keep the same semantics.
 * Always resolve colours inside the current drawing appearance. */
typedef NS_ENUM(NSInteger, AscoltoTone) {
    AscoltoToneSuccess = 0, /* configured / granted */
    AscoltoToneRequired,    /* missing mandatory permission */
    AscoltoToneOptional,    /* optional, not active */
    AscoltoToneNeutral      /* not applicable */
};

typedef NS_ENUM(NSInteger, AscoltoButtonStyle) {
    AscoltoButtonStylePrimary = 0, /* filled identity green, white title */
    AscoltoButtonStylePlain,       /* card fill, ink title */
    AscoltoButtonStyleText,        /* no fill, ink title */
    AscoltoButtonStyleDestructive  /* soft red fill, red title */
};

/* Rounded fill that resolves its colours at draw time, so dark/light and
 * appearance changes never freeze a stale CGColor. */
@interface AscoltoFillView : NSView
@property (nonatomic, strong) NSColor* fillColor;
@property (nonatomic, strong) NSColor* borderColor;
@property (nonatomic, assign) CGFloat cornerRadius;
@property (nonatomic, assign) CGFloat borderWidth;
/* Top-left origin for board-like layouts; default bottom-left (AppKit). */
@property (nonatomic, assign) BOOL topLeftOrigin;
@end

/* Status pill used by Home, Calls and onboarding. */
@interface AscoltoStatusPill : AscoltoFillView
@property (nonatomic, strong) NSTextField* label;
- (void)setText:(NSString*)text tone:(AscoltoTone)tone;
@end

@interface AscoltoButton : NSButton
@property (nonatomic, assign) AscoltoButtonStyle style;
+ (instancetype)title:(NSString*)title style:(AscoltoButtonStyle)style target:(id)target action:(SEL)action;
@end

@interface AscoltoTheme : NSObject
+ (NSColor*)canvas;       /* window canvas #E8EBE4 */
+ (NSColor*)surface;      /* content surface #FCFDFB */
+ (NSColor*)screen;       /* v2 screen background #F7F8F3 */
+ (NSColor*)field;        /* filled search pill #ECEDE5 */
+ (NSColor*)card;         /* raised card #FFFFFF */
+ (NSColor*)subtle;       /* quiet fill #F1F2ED */
+ (NSColor*)rule;         /* 1 px border #DDE4DC */
+ (NSColor*)ink;          /* primary text #1C3029 */
+ (NSColor*)muted;        /* secondary text #64766D */
+ (NSColor*)primary;      /* deep green identity #17372F */
+ (NSColor*)primaryButton; /* filled button surface, readable in both modes */
+ (NSColor*)controlFill;   /* secondary button surface above a card */
+ (NSColor*)accent;       /* live / listening #2F6B4F */
+ (NSColor*)toneFill:(AscoltoTone)tone;
+ (NSColor*)toneInk:(AscoltoTone)tone;
/* 1 px border that belongs to a tone fill (the recording card's pink edge). */
+ (NSColor*)toneBorder:(AscoltoTone)tone;
/* Pastel avatar per speaker: one fill and one ink, shared by turns, the audio
 * timeline and the call detail's Dettagli column. */
+ (NSColor*)speakerFill:(NSInteger)index;
+ (NSColor*)speakerInk:(NSInteger)index;
/* Mid tone for the audio timeline's speaker segments, readable at 5 px. */
+ (NSColor*)speakerSegment:(NSInteger)index;
/* Soft green behind the turn being played. */
+ (NSColor*)highlight;
+ (NSFont*)displayFont;
+ (NSFont*)titleFont;
+ (NSFont*)bodyFont;
+ (NSFont*)captionFont;
+ (NSFont*)microFont;
+ (NSFont*)semiboldFontOfSize:(CGFloat)size;
+ (NSFont*)mediumFontOfSize:(CGFloat)size;
+ (CGFloat)xs;
+ (CGFloat)gap;
+ (CGFloat)inset;
+ (CGFloat)cardInset;
/* Quiet card: card fill, 1 px rule border, 14 px radius. */
+ (NSView*)cardView;
+ (AscoltoStatusPill*)statusPill:(NSString*)text tone:(AscoltoTone)tone;
+ (void)styleCard:(NSView*)view;
+ (NSTextField*)label:(NSString*)text font:(NSFont*)font color:(NSColor*)color;
+ (NSView*)ruleView;
/* 26 pt rounded status tile with a crisp template SF Symbol. */
+ (NSView*)statusBadge:(AscoltoTone)tone symbol:(NSString*)symbolName;
+ (NSImage*)symbolNamed:(NSString*)symbolName pointSize:(CGFloat)size weight:(NSFontWeight)weight;
@end
