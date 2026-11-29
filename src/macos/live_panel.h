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
