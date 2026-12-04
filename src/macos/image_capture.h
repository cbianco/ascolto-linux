#import <Foundation/Foundation.h>
@class UNUserNotificationCenter;

/* One image the user produced during a call: a screenshot file found by
 * Spotlight, or an image that appeared on the clipboard (written to a
 * temporary PNG the capture removes once it is copied into the call). */
@interface AscoltoCapturedImage : NSObject
@property (nonatomic, copy) NSString* path;
@property (nonatomic, strong) NSDate* date;
/* "screenshot" or "clipboard". */
@property (nonatomic, copy) NSString* source;
@property (nonatomic, assign) BOOL temporary;
@end

/* A place images come from while a call records. start begins reporting
 * images made from now on; stop ends it. Sources call found on the main
 * thread. Tests inject their own. */
@protocol AscoltoImageSource <NSObject>
@property (nonatomic, copy) void (^found)(AscoltoCapturedImage* image);
- (void)start;
- (void)stop;
@end

/* Spotlight's live query for screen captures (kMDItemIsScreenCapture), with
 * the capture time from the item's content creation date, not its name. */
@interface AscoltoScreenshotSource : NSObject <AscoltoImageSource>
@end

/* Polls the pasteboard change count; reading the content happens only when
 * the change carries an image. Every change time is remembered so a later
 * ⌘V can place the image at the moment it was copied. */
@interface AscoltoClipboardSource : NSObject <AscoltoImageSource>
@end

/* When the general pasteboard reached a change count during a recorded call;
 * nil for a change Ascolto did not see. */
NSDate* AscoltoClipboardChangeDate(NSInteger changeCount);
void AscoltoRememberClipboardChange(NSInteger changeCount, NSDate* date);

/* Adds what the user captures during a call to that call's transcript. The
 * menu bar reports the recording state on every refresh. Screenshots keep
 * arriving for a short tail after the end, because Spotlight indexes them a
 * few seconds late; only images made inside the call and outside its pauses
 * are added. */
@interface AscoltoImageCapture : NSObject
- (instancetype)initWithConfigPath:(NSString*)configPath;
/* Injected for tests; the defaults are the real sources. */
@property (nonatomic, strong) id<AscoltoImageSource> screenshots;
@property (nonatomic, strong) id<AscoltoImageSource> clipboard;
/* Seconds the screenshot query keeps running after the call ends. */
@property (nonatomic, assign) NSTimeInterval tail;
/* Adds the file to the call; the default stores it in the archive. */
@property (nonatomic, copy) void (^add)(int64_t sessionID, AscoltoCapturedImage* image, int64_t offsetMS,
                                         void (^done)(int64_t imageID));
/* Called after an image was added: notify (when enabled) and refresh views. */
@property (nonatomic, copy) void (^added)(int64_t sessionID, int64_t imageID, AscoltoCapturedImage* image, BOOL notify);
/* Recording state of the current call; session 0 means no call. The options
 * are read when a call starts. started is the call's start time. */
- (void)updateSession:(int64_t)sessionID started:(NSDate*)started paused:(BOOL)paused
          screenshots:(BOOL)screenshots clipboard:(BOOL)clipboard notify:(BOOL)notify;
/* Effective capture and notification preferences, or nil outside a call. */
@property (nonatomic, readonly) NSDictionary<NSString*, NSNumber*>* currentCallOptions;
@property (nonatomic, readonly) BOOL watchingScreenshots;
@property (nonatomic, readonly) BOOL watchingClipboard;
@end

/* Posted on the main thread with userInfo {sessionID} when a call's images
 * change, so an open detail reloads them. */
extern NSNotificationName const AscoltoCallImagesChangedNotification;

/* Posts "Screenshot aggiunto" for one added image, grouped per call; a click
 * opens the call through the ready-notification handler. A nil center uses the
 * current app bundle’s notification center. */
void AscoltoPostImageNotification(UNUserNotificationCenter* center, int64_t sessionID, int64_t imageID, NSString* callTitle, NSString* source,
                                  NSString* path, NSDate* date);
