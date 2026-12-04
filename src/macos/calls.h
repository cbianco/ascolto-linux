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
/* Local re-transcription: installed catalog, fixture and language list come
 * from the window's options, like the settings pages. */
@property (nonatomic, strong) NSData* localModelsFixture;
@property (nonatomic, copy) NSMenu* (^localLanguageMenu)(void);
@property (nonatomic, copy) void (^manageTranscriptionModels)(void);
/* Session actions of the recording card; the menu controller owns the queue. */
@property (nonatomic, copy) void (^togglePause)(void);
@property (nonatomic, copy) void (^stopRecording)(void);
/* Optional override for folder import so AppKit tests can supply a mocked
 * summary without spawning Python. */
@property (nonatomic, copy) void (^importFolderHandler)(NSString* folderPath, NSString* configPath,
                                                      void (^completion)(NSDictionary* summary, NSString* errorMessage));
/* Optional override of Quick Look for a transcript image, for tests. */
@property (nonatomic, copy) void (^previewImageHandler)(NSString* path);
/* ⌘V in the call's transcript: adds the clipboard image; NO when nothing was
 * added (no transcript open, or no image on the pasteboard). */
- (BOOL)pasteImageFromPasteboard:(NSPasteboard*)pasteboard;
- (void)reload;
/* Opens one call's detail, now or as soon as the list has loaded it. */
- (void)openSession:(int64_t)sessionID;
/* Opens the call on its Transcript tab, scrolled to one of its images. */
- (void)openSession:(int64_t)sessionID revealImage:(int64_t)imageID;
- (void)importFolderAtPath:(NSString*)folderPath;
- (void)stopLoading;
/* Re-reads copied permission and session state so the setup banner and the
 * recording card follow Settings. */
- (void)refreshSetup;
/* The payload the cloud confirmation will send, including the selection it
   displayed. Exposed so tests can inspect it without uploading. */
- (NSDictionary*)cloudTranscriptionRequest;
/* Presents the model, precision and language choice for one call. Recovery in
 * the Advanced activity list lands on this same sheet. */
- (void)presentRetranscriptionForSession:(int64_t)sessionID language:(NSString*)language
                                    window:(NSWindow*)window
                              completion:(void (^)(BOOL queued, NSString* message))completion;
@end
