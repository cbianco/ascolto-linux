#import <Foundation/Foundation.h>

/* Read-only summaries of recorded calls, loaded off the UI thread.
 * The database is authoritative; files are only inspected for the live
 * translation folder that lives beside the transcript. Local retranscription
 * versions are children of one call and never become a second row. */
@interface AscoltoCallRecord : NSObject
@property (nonatomic, assign) int64_t sessionID;
@property (nonatomic, copy) NSString* title;
@property (nonatomic, copy) NSString* machineState;
@property (nonatomic, strong) NSDate* started;
@property (nonatomic, strong) NSDate* ended;
@property (nonatomic, assign) NSInteger participants;
@property (nonatomic, copy) NSString* transcriptPath;
@property (nonatomic, copy) NSString* recapPath;
@property (nonatomic, copy) NSString* folderPath;
@property (nonatomic, copy) NSString* translationPath;
@property (nonatomic, copy) NSString* snippet;
/* Every committed turn of this call and of its local retranscription versions. */
@property (nonatomic, copy) NSString* transcriptText;
@property (nonatomic, assign) BOOL failed;
- (NSString*)durationText;
- (NSString*)participantsText;
@end

/* One committed turn of the canonical transcript. Times are offsets inside the
 * recording, the same timeline the audio bar uses. */
@interface AscoltoCallTurn : NSObject
@property (nonatomic, copy) NSString* speakerLabel;
@property (nonatomic, assign) int64_t startMS;
@property (nonatomic, assign) int64_t endMS;
@property (nonatomic, copy) NSString* text;
/* The turn comes from the call audio, so live translation can belong to it. */
@property (nonatomic, assign) BOOL others;
/* Italian text of the live translation segments whose time overlaps this turn
 * most; empty when the turn has none. */
@property (nonatomic, copy) NSString* translation;
@end

/* Runs the query on a private serial queue and calls back on the main queue. */
void AscoltoLoadRecentCalls(NSString* configPath, NSInteger limit, void (^completion)(NSArray<AscoltoCallRecord*>* calls));

/* Facts that belong to one call and are read only when its detail opens. */
@interface AscoltoCallDetail : NSObject
@property (nonatomic, copy) NSArray<NSString*>* speakerLabels;
/* Language of the committed turns, empty when nothing was transcribed. */
@property (nonatomic, copy) NSString* language;
@property (nonatomic, copy) NSString* transcriptionModelID;
/* Every recorded artifact kind and path; callers show only existing files. */
@property (nonatomic, copy) NSDictionary<NSString*, NSString*>* artifacts;
@property (nonatomic, assign) NSInteger turnCount;
/* Every committed turn in time order; the Transcript tab renders these. */
@property (nonatomic, copy) NSArray<AscoltoCallTurn*>* turns;
/* The live translation artifact paired at least one segment to a turn, so the
 * Transcript tab offers Originale, Entrambi and Italiano. */
@property (nonatomic, assign) BOOL translated;
/* Bounded previews read off the UI thread with the rest of the detail. */
@property (nonatomic, copy) NSString* recapMarkdown;
@property (nonatomic, copy) NSString* transcriptMarkdown;
/* Latest local (re)transcription of this call: its own job or the newest
 * version, empty when none ran. The Activity tab renders these states. */
@property (nonatomic, copy) NSString* localTranscriptionState;
@property (nonatomic, copy) NSString* localTranscriptionModelID;
@property (nonatomic, copy) NSString* localTranscriptionError;
@property (nonatomic, copy) NSString* localTranscriptionLanguage;
/* Kept stereo M4A audio, a finished call and no version already running. */
@property (nonatomic, assign) BOOL canRetranscribe;
@end

void AscoltoLoadCallDetail(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallDetail* detail));
/* Bounded preview for the call detail tabs. */
NSString* AscoltoReadPreview(NSString* path, NSUInteger maxCharacters);

/* Archive writes, both off the UI thread. Rename keeps the artifact file names
 * and refuses an empty title. Delete moves the call folder and those of its
 * local retranscription versions to the Trash first, then removes the rows; a
 * Trash failure leaves the call intact. */
void AscoltoRenameCall(NSString* configPath, int64_t sessionID, NSString* title,
                       void (^completion)(BOOL saved));
void AscoltoDeleteCall(NSString* configPath, int64_t sessionID,
                       void (^completion)(BOOL deleted, NSArray<NSString*>* trashedPaths));
