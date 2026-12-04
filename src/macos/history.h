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
/* The shown recap is provisional: the call has no final summary yet. */
@property (nonatomic, assign) BOOL recapProvisional;
@property (nonatomic, copy) NSString* folderPath;
@property (nonatomic, copy) NSString* translationPath;
/* Caption turns that actually reached the provider, and those that did not. */
@property (nonatomic, assign) NSInteger translationTurns;
@property (nonatomic, assign) NSInteger translationUnavailable;
@property (nonatomic, copy) NSString* snippet;
/* A search match in a particular transcript opens that version. A title
 * or date match leaves the usual call overview selected. */
@property (nonatomic, assign) int64_t matchedTranscriptID;
@property (nonatomic, assign) BOOL failed;
/* Work still running after capture: "queued", "transcribing" (with
 * processingPercent), "compressing" for the audio archive, or empty once the
 * call is ready or its job ended without a transcript. */
@property (nonatomic, assign) BOOL audioSaveFailed;
@property (nonatomic, copy) NSString* processingStage;
@property (nonatomic, assign) NSInteger processingPercent;
- (NSString*)durationText;
- (NSString*)participantsText;
@end

/* One committed turn of the canonical transcript. Times are offsets inside the
 * recording, the same timeline the audio bar uses. */
@interface AscoltoCallTurn : NSObject
@property (nonatomic, copy) NSString* speakerLabel;
/* Capture channel of the speaker row; a rename or merge stays inside it. */
@property (nonatomic, copy) NSString* channel;
@property (nonatomic, assign) int64_t startMS;
@property (nonatomic, assign) int64_t endMS;
@property (nonatomic, copy) NSString* text;
/* The turn comes from the call audio, so live translation can belong to it. */
@property (nonatomic, assign) BOOL others;
/* Italian text of the live translation segments whose time overlaps this turn
 * most; empty when the turn has none. */
@property (nonatomic, copy) NSString* translation;
/* A live turn whose source text is still a changeable draft: rendered in the
 * accent colour until it settles or is refined. */
@property (nonatomic, assign) BOOL draft;
/* The archive row, for manual corrections; 0 for cloud and live turns. */
@property (nonatomic, assign) int64_t utteranceID;
/* The text or speaker differs from what the model produced. */
@property (nonatomic, assign) BOOL corrected;
/* The text was corrected, so a live translation describes the old words. */
@property (nonatomic, assign) BOOL translationStale;
/* Latest correction: "user" or a model id, and when; nil without one. */
@property (nonatomic, copy) NSString* lastEditAuthor;
@property (nonatomic, strong) NSDate* lastEditDate;
@end

/* One image of the call (screenshot, clipboard or dropped), at its offset on
 * the recording timeline. */
@interface AscoltoCallImage : NSObject
@property (nonatomic, assign) int64_t imageID;
@property (nonatomic, copy) NSString* path;
@property (nonatomic, assign) int64_t offsetMS;
@property (nonatomic, copy) NSString* source;
@end

/* One step of a turn's correction history, oldest first. The first step is
 * the model's own value, authored by the version's model. */
@interface AscoltoTurnEdit : NSObject
@property (nonatomic, copy) NSString* field;
@property (nonatomic, copy) NSString* value;
@property (nonatomic, copy) NSString* author;
@property (nonatomic, strong) NSDate* date;
@end

/* A turn's history, read off the UI thread. */
void AscoltoLoadTurnHistory(NSString* configPath, int64_t utteranceID, NSString* modelID,
                            void (^completion)(NSArray<AscoltoTurnEdit*>* edits));

/* Runs the query on a private serial queue and calls back on the main queue. */
void AscoltoLoadImageNotificationInfo(NSString* config, int64_t sessionID, int64_t imageID,
                                      void (^completion)(NSString* title, NSString* path));
void AscoltoLoadCallByID(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallRecord* call));
void AscoltoLoadCallPage(NSString* configPath, NSString* search, AscoltoCallRecord* after,
                         NSInteger limit, void (^completion)(NSArray<AscoltoCallRecord*>* calls, BOOL hasMore));

/* One readable transcript of a call: the original, or a completed local
 * retranscription version kept as a child session of the same call. */
@interface AscoltoTranscriptVersion : NSObject
/* The session whose turns and speakers this version reads. */
@property (nonatomic, assign) int64_t sessionID;
@property (nonatomic, assign) BOOL original;
@property (nonatomic, copy) NSString* modelID;
/* When the version was queued; nil for the original. */
@property (nonatomic, strong) NSDate* created;
@end

/* Facts that belong to one call and are read only when its detail opens. */
@interface AscoltoCallDetail : NSObject
/* The original and every completed retranscription, oldest first; empty
 * when the call has only its original transcript. */
@property (nonatomic, copy) NSArray<AscoltoTranscriptVersion*>* versions;
/* Session whose turns, speakers, language and model the detail carries: the
 * newest version unless another one was asked for. A speaker rename applies
 * to this session. */
@property (nonatomic, assign) int64_t shownSessionID;
@property (nonatomic, copy) NSArray<NSString*>* speakerLabels;
/* Channel of each speaker label, in the same order as speakerLabels. */
@property (nonatomic, copy) NSArray<NSString*>* speakerChannels;
/* Calendar attendee names of the call, in the order the calendar returned
 * them; the speaker rename suggests these. */
@property (nonatomic, copy) NSArray<NSString*>* attendees;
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
/* Optional cloud transcription of this call: its selection is usable, so the
 * Transcript tab offers the per-call action beside the audio bar. */
@property (nonatomic, assign) BOOL cloudTranscriptionAllowed;
@property (nonatomic, copy) NSString* cloudTranscriptionProvider;
/* The provider's machine identifier, which the worker compares against. */
@property (nonatomic, copy) NSString* cloudTranscriptionProviderCode;
@property (nonatomic, copy) NSString* cloudTranscriptionModelID;
/* Turns of the newest completed cloud transcription, attached to this same
 * call; empty when none ran. The canonical turns stay the reference. */
@property (nonatomic, copy) NSArray<AscoltoCallTurn*>* cloudTurns;
/* The detail renders a bounded number of captions and says when it stopped. */
@property (nonatomic, assign) BOOL translationTruncated;
/* A kept recording to hear, and the exact inputs the cloud worker uploads:
   a ready JSONL plus a stereo M4A or both channel files. */
@property (nonatomic, assign) BOOL playbackAvailable;
@property (nonatomic, assign) BOOL uploadInputsAvailable;
/* The artifacts whose file the history queue found readable, by kind. Reading
   the archive happens there, never on the main thread while rendering. */
@property (nonatomic, copy) NSDictionary<NSString*, NSString*>* readableArtifacts;
@property (nonatomic, copy) NSDictionary<NSString*, NSDate*>* modifiedDates;
@property (nonatomic, copy) NSString* cloudResultModel;
/* Images of the call whose copy still exists, in offset order. They belong to
 * the call, so every transcript version shows them. */
@property (nonatomic, copy) NSArray<AscoltoCallImage*>* images;
/* Turns of the shown version the user corrected. */
@property (nonatomic, assign) NSInteger correctionCount;
/* The summary used a different transcript version or an older correction revision. */
@property (nonatomic, assign) BOOL recapStale;
@end

void AscoltoLoadCallDetail(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallDetail* detail));
/* The same detail showing one transcript version: versionSessionID is a
 * version's sessionID, or 0 for the newest. An unknown one shows the newest. */
void AscoltoLoadCallDetailVersion(NSString* configPath, int64_t sessionID, int64_t versionSessionID,
                                  void (^completion)(AscoltoCallDetail* detail));
/* Bounded preview for the call detail tabs. */
NSString* AscoltoReadPreview(NSString* path, NSUInteger maxCharacters);

/* Files queued by a committed deletion are retried when Calls opens. Pending
 * paths can be shown even after the removed call has disappeared from the list. */
void AscoltoRetryPendingTrash(NSString* config, void (^completion)(NSArray<NSString*>* paths));
void AscoltoRenameCall(NSString* configPath, int64_t sessionID, NSString* title,
                       void (^completion)(BOOL saved));
void AscoltoDeleteCall(NSString* configPath, int64_t sessionID,
                       void (^completion)(BOOL deleted, NSArray<NSString*>* trashedPaths));

/* Readable name for an archive speaker label: "ME" reads as You, "SYS" as
 * Others and "SPEAKER_2" as Speaker 2. The transcript, the details column and
 * the rename field all use this one reading. */
NSString* AscoltoSpeakerName(NSString* label);

/* Renames one speaker for the whole call, off the UI thread. A name that
 * another speaker on the same channel already shows merges the two: every
 * utterance moves to the kept speaker before the renamed row is removed, so no
 * turn is lost. Labels stay unique per session and channel, so a label in the
 * other channel keeps its own row. */
void AscoltoRenameSpeaker(NSString* configPath, int64_t sessionID, NSString* channel,
                          NSString* label, NSString* name,
                          void (^completion)(BOOL saved));

/* Manual corrections, off the UI thread, recorded with author "user". An empty
 * text is refused. A nil or empty label moves the turn to a new speaker on its
 * channel, whose label comes back in createdLabel. */
void AscoltoCorrectTurnText(NSString* configPath, int64_t utteranceID, NSString* text,
                            void (^completion)(BOOL saved));
void AscoltoMoveTurnSpeaker(NSString* configPath, int64_t utteranceID, NSString* label,
                            void (^completion)(BOOL saved, NSString* createdLabel));

/* Call images, off the UI thread. Add copies the file into the call's
 * Screenshots/ folder; captured is nil when unknown. */
void AscoltoAddCallImage(NSString* configPath, int64_t sessionID, NSString* path, int64_t offsetMS,
                         NSString* source, NSDate* captured, void (^completion)(int64_t imageID));
void AscoltoMoveCallImage(NSString* configPath, int64_t imageID, int64_t offsetMS,
                          void (^completion)(BOOL saved));
void AscoltoRemoveCallImage(NSString* configPath, int64_t imageID, void (^completion)(BOOL removed));
