#import <Cocoa/Cocoa.h>

#include "ascolto.h"

/* Last live original/translation pair, for the menu and Home summaries. */
void ascolto_live_last_pair(ascolto_live_app_t* app, NSString** original,
                            NSString** translation, NSString** status);

/* Floating live translation panel from the v2 design. It reads copied live
 * state only; session actions are injected by the menu controller so the panel
 * never takes focus or owns a session. */
@interface AscoltoLivePanel : NSObject

@property (nonatomic, strong) NSPanel* panel;
@property (nonatomic, copy) void (^openLiveSettings)(void);
@property (nonatomic, copy) void (^togglePause)(void);
@property (nonatomic, copy) void (^stopRecording)(void);

- (instancetype)initWithApp:(ascolto_live_app_t*)app;
- (void)show;
- (void)hide;
- (void)refresh;

@end
