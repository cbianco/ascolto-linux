#import <Cocoa/Cocoa.h>

/* Calls: history list and a compact call detail with Recap, Transcript,
 * Translation and Activity tabs. Data comes from the SQLite archive. */
@interface AscoltoCallsViewController : NSViewController
@property (nonatomic, copy) NSDictionary* (^snapshot)(void);
@property (nonatomic, copy) void (^openSettings)(void);
@property (nonatomic, copy) void (^startRecording)(void);
@property (nonatomic, copy) void (^openActivity)(void);
@property (nonatomic, copy) void (^openPath)(NSString* path);
- (void)reload;
- (void)stopLoading;
@end
