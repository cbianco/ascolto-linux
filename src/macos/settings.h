#import <Cocoa/Cocoa.h>
@interface AscoltoSettingsWindow : NSWindowController
@property (readonly) NSInteger attentionCount;
- (instancetype)initWithOptions:(NSDictionary* (^)(void))options target:(id)target;
- (void)showSettings;
- (void)showCalls;
/* Opens the Call page on one call's detail, as a ready notification does. */
- (void)showCallForSession:(int64_t)sessionID;
- (void)showCallForSession:(int64_t)sessionID revealImage:(int64_t)imageID;
/* Re-present the shared window without changing the current section. */
- (void)presentWindow;
- (void)showSection:(NSString*)identifier;
- (void)showActivity;
- (void)stopActivityRefresh;
- (void)refreshNativeValues;
- (void)cancelWorker;
- (void)performAITask:(NSString*)action;
- (void)openModelSheet:(id)sender;
- (void)closeModelSheet:(id)sender;
- (void)confirmDisconnect:(id)sender;
- (void)cancelDisconnectSheet:(id)sender;
- (void)confirmDisconnectSheet:(id)sender;
/* The request the automatic-summaries switch sends, bound to the provider and
   model this page displays. Exposed so tests can inspect it without a worker. */
- (NSDictionary*)automaticSummariesRequestForEnabled:(BOOL)enabled;
@end
