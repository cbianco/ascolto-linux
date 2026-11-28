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
/* Bounded previews read off the UI thread with the rest of the detail. */
@property (nonatomic, copy) NSString* recapMarkdown;
@property (nonatomic, copy) NSString* transcriptMarkdown;
@end

void AscoltoLoadCallDetail(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallDetail* detail));
/* Bounded preview for the call detail tabs. */
NSString* AscoltoReadPreview(NSString* path, NSUInteger maxCharacters);
