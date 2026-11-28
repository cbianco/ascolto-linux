#import <Cocoa/Cocoa.h>

/* Calls: the searchable history list (one card per call, grouped by day) and a
 * compact call detail with Recap, Transcript, Translation and Activity tabs.
 * Data comes from the SQLite archive. */
@interface AscoltoCallsViewController : NSViewController
@property (nonatomic, copy) NSDictionary* (^snapshot)(void);
@property (nonatomic, copy) void (^openSettings)(void);
@property (nonatomic, copy) void (^openActivity)(void);
@property (nonatomic, copy) void (^openPath)(NSString* path);
- (void)reload;
- (void)stopLoading;
/* Re-reads copied permission state so the setup banner follows Settings. */
- (void)refreshSetup;
@end
