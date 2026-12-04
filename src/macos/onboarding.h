#import <Cocoa/Cocoa.h>

/* First-run wizard from the approved redesign. It only asks for what the
 * product needs; every step stays skippable and changes apply immediately. */
@interface AscoltoOnboardingController : NSWindowController
@property (nonatomic, copy) NSDictionary* (^snapshot)(void);
@property (nonatomic, copy) void (^requestPermission)(NSString* kind);
@property (nonatomic, copy) void (^setLiveTranslation)(BOOL enabled);
@property (nonatomic, copy) void (^openSettings)(NSString* section);
@property (nonatomic, copy) void (^finish)(void);
- (instancetype)init;
- (void)present;
@end
