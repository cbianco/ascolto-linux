#import <Cocoa/Cocoa.h>

/* Home: live status surface. Reads copied snapshot values only. */
@interface AscoltoHomeViewController : NSViewController
@property (nonatomic, copy) NSDictionary* (^snapshot)(void);
@property (nonatomic, copy) void (^openSettings)(void);
@property (nonatomic, copy) void (^openCalls)(void);
@property (nonatomic, copy) void (^openLivePanel)(void);
@property (nonatomic, copy) void (^toggleLiveTranslation)(void);
@property (nonatomic, copy) void (^toggleRecording)(void);
@property (nonatomic, copy) void (^togglePause)(void);
@property (nonatomic, copy) void (^openPath)(NSString* path);
- (void)refresh;
- (void)stopRefreshing;
@end
