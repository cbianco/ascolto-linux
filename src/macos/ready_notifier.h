#import <Foundation/Foundation.h>

/* Readiness of one call after capture, read from the archive off the UI
 * thread. "pending" while the post-call job or the audio compression still
 * runs, "ready" or "failed" once the job ended, "none" for a session without
 * its own post-call job (a retranscription version or an unknown call). */
void AscoltoLoadCallReadiness(NSString* configPath, int64_t sessionID,
                              void (^completion)(NSString* state, NSString* title));

/* Says once when a call recorded in this run of the app is ready: transcript
 * done and audio compressed, or the transcription failed. The menu bar passes
 * the sessions it sees ending or transcribing; the notifier polls each one
 * until it settles, then calls post on the main thread. */
@interface AscoltoReadyNotifier : NSObject
- (instancetype)initWithConfigPath:(NSString*)configPath
                              post:(void (^)(int64_t sessionID, NSString* title, BOOL failed))post;
- (void)watchSession:(int64_t)sessionID;
/* Called from a frequent timer; reads the archive at most every interval. */
- (void)poll;
@property (nonatomic, assign) NSTimeInterval interval;
@property (nonatomic, readonly) NSUInteger watchedCount;
@end

/* Posts the system notification for a ready call; a click calls open with its
 * session. Without an app bundle (tests, harnesses) nothing is posted. */
void AscoltoPostReadyNotification(int64_t sessionID, NSString* title, BOOL failed);
void AscoltoSetReadyNotificationHandler(void (^open)(int64_t sessionID));
/* A click on an image notification opens the call scrolled to that image. */
void AscoltoSetImageNotificationHandler(void (^open)(int64_t sessionID, int64_t imageID));
