#import <Cocoa/Cocoa.h>
#include "ascolto/local_stt.h"

/* Calls: the searchable history list (one card per call, grouped by day) and the
 * call detail with Summary, Transcript and Activity tabs plus its Dettagli
 * column. Data comes from the SQLite archive. */
@interface AscoltoCallsViewController : NSViewController
@property (nonatomic, copy) NSDictionary* (^snapshot)(void);
@property (nonatomic, copy) void (^openSettings)(void);
@property (nonatomic, copy) void (^openActivity)(void);
@property (nonatomic, copy) void (^openPath)(NSString* path);
/* Optional catalog so the detail names the model that transcribed a call. */
@property (nonatomic, assign) ascolto_local_models_t* localModels;
- (void)reload;
- (void)stopLoading;
/* Re-reads copied permission state so the setup banner follows Settings. */
- (void)refreshSetup;
@end
