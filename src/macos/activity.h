#import <Cocoa/Cocoa.h>

/* Board 08b: one compact list of calls and their latest operation. The worker
 * snapshot carries titles too, so the list never opens the archive itself. */
@interface AscoltoActivityViewController : NSViewController
@property (readonly) NSInteger attentionCount;
/* Retry of a failed transcription opens the call's own model, precision and
 * language choice. Arguments: the call and its saved transcription language. */
@property (nonatomic, copy) void (^openRetranscription)(int64_t sessionID, NSString* language, void (^completion)(BOOL queued, NSString* message));
- (instancetype)initWithConfig:(NSString*)config;
/* The operation descriptors the detail card and list render for one call, in
   order. Exposed so tests can check tone and status without pixel inspection. */
- (NSArray*)operationsForCall:(NSDictionary*)call;
- (void)showActivity;
- (void)stopRefreshing;
@end
