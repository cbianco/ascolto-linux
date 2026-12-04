#import <Cocoa/Cocoa.h>

#include "ascolto.h"

/* Notification sent when live translation panel settings change in Settings. */
static NSString* const AscoltoLivePanelSettingsDidChangeNotification = @"AscoltoLivePanelSettingsDidChangeNotification";

/* Shared live panel defaults accessors. */
static inline BOOL AscoltoLivePanelHideOnShare(void) {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelHideOnShare"];
    return stored ? [stored boolValue] : YES;
}

static inline BOOL AscoltoLivePanelStayOpen(void) {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelStayOpen"];
    return stored ? [stored boolValue] : NO;
}

static inline NSInteger AscoltoLivePanelTextSizeIndex(void) {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:@"livePanelTextSize"];
    if (!stored) return 1;
    NSInteger val = [stored integerValue];
    return MIN(MAX(val, 0), 2);
}

/* One live turn as the panel and the call detail render it. The stable ID is
 * (channel, ordinal); time is derived from startSeconds, refined tells a
 * corrected turn from a draft, and settled says the draft can no longer
 * change. */
@interface AscoltoLiveTurn : NSObject
@property (nonatomic, assign) NSInteger channel;
@property (nonatomic, assign) BOOL mic;
@property (nonatomic, assign) NSUInteger ordinal;
@property (nonatomic) int64_t archiveSegment;
@property (nonatomic) BOOL translationRequested;
@property (nonatomic) BOOL translationPending;
@property (nonatomic, assign) double startSeconds;
@property (nonatomic, assign) double endSeconds;
@property (nonatomic, assign) BOOL refined;
@property (nonatomic, assign) BOOL settled;
@property (nonatomic, copy) NSString* time;
@property (nonatomic, copy) NSString* speaker;
@property (nonatomic, copy) NSString* language;
@property (nonatomic, copy) NSString* original;
@property (nonatomic, copy) NSString* translation;
@end

/* The copied live turn store as display turns; the live panel and the call
 * detail of the call being recorded read the same copied state through this
 * converter. */
NSArray<AscoltoLiveTurn*>* ascolto_live_turns_to_models(const ascolto_live_turns_t* store);

/* Last live original/translation pair, for the menu and Home summaries. */
void ascolto_live_last_pair(ascolto_live_app_t* app, NSString** original,
                            NSString** translation, NSString** status);

/* Floating live translation panel from the v2 design. It reads copied live
 * state only; session actions are injected by the menu controller so the panel
 * never takes focus or owns a session. */
@interface AscoltoLivePanel : NSObject

@property (nonatomic, strong) NSPanel* panel;
@property (nonatomic, readonly) CGFloat textSize;
@property (nonatomic, copy) void (^openLiveSettings)(void);
@property (nonatomic, copy) void (^togglePause)(void);
@property (nonatomic, copy) void (^stopRecording)(void);

- (instancetype)initWithApp:(ascolto_live_app_t*)app;
- (void)show;
- (void)hide;
- (void)refresh;
- (void)applySettings;

@end
