#import "history.h"
#import "ready_notifier.h"
#import "strings.h"
#import <sqlite3.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>
#include "ascolto/database.h"
#include "ascolto/live_translation.h"
#include "ascolto/storage.h"

static dispatch_queue_t history_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("ascolto.history", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

/* The history reader never writes a row, but the connection needs write access
 * so SQLite can recover or checkpoint a WAL left by the last writer; a
 * read-only connection fails with "unable to open database file" instead.
 * The wait covers a writer that is still finishing; this runs off the UI thread. */
static sqlite3* open_history_database(NSString* config) {
    NSString* path = [config stringByDeletingLastPathComponent];
    NSString* database = [path stringByAppendingPathComponent:@"ascolto.sqlite3"];
    sqlite3* db = NULL;
    if (sqlite3_open_v2(database.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        db = NULL;
        if (sqlite3_open_v2(database.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, NULL) != SQLITE_OK) {
            if (db) sqlite3_close(db);
            return NULL;
        }
    }
    sqlite3_busy_timeout(db, 2000);
    return db;
}

@implementation AscoltoCallImage
@end

@implementation AscoltoTurnEdit
@end

@implementation AscoltoCallTurn
@end

@implementation AscoltoCallDetail
@end

@implementation AscoltoTranscriptVersion
@end

/* One translated segment of the live transcript, placed on the recording
 * timeline. */
@interface AscoltoCallTranslation : NSObject
@property (nonatomic, assign) int64_t startMS;
@property (nonatomic, assign) int64_t endMS;
@property (nonatomic, copy) NSString* text;
@property (nonatomic, copy) NSString* channel;
@end

@implementation AscoltoCallTranslation
@end

/* Stable archive labels ("ME", "SPEAKER_2") become readable participant names.
 * Rename compares and stores names through this same reading, so a name the
 * user typed ("Progetto 2") keeps its own digits instead of reading as a
 * speaker number. */
NSString* AscoltoSpeakerName(NSString* label) {
    if (!label.length) return @"—";
    /* Imported turns fall back to the capture channel when no speaker row exists. */
    if ([label isEqual:@"ME"] || [label isEqual:@"MIC"]) return ASTR(@"You");
    if ([label isEqual:@"SYS"]) return ASTR(@"Others");
    NSString* prefix = @"SPEAKER_";
    if (label.length > prefix.length && [label.uppercaseString hasPrefix:prefix]) {
        NSString* digits = [label substringFromIndex:prefix.length];
        if ([digits rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound)
            return [NSString stringWithFormat:ASTR(@"Speaker %@"), digits];
    }
    return label;
}

/* The session stores the calendar's names as one comma-separated string. */
static NSArray<NSString*>* speaker_suggestions(NSString* text) {
    if (!text.length) return @[];
    NSMutableArray<NSString*>* names = [NSMutableArray array];
    for (NSString* part in [text componentsSeparatedByString:@","]) {
        NSString* name = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length && ![names containsObject:name]) [names addObject:name];
    }
    return names;
}

@implementation AscoltoCallRecord

- (NSString*)durationText {
    if (!self.started || !self.ended) return @"—";
    NSInteger seconds = MAX(0, (NSInteger)llround([self.ended timeIntervalSinceDate:self.started]));
    if (seconds < 60) return [NSString stringWithFormat:@"%ld s", (long)seconds];
    return [NSString stringWithFormat:@"%ld min", (long)(seconds / 60)];
}

- (NSString*)participantsText {
    if (self.participants <= 0) return @"—";
    return [NSString stringWithFormat:@"%ld", (long)self.participants];
}

@end

/* Streams a JSONL file line by line. A prefix cut hides the end of a long call's
 * artifact, which is exactly where the later turns and their captions are. */
static void for_each_json_line(NSString* path, BOOL (^block)(NSDictionary* entry)) {
    NSFileHandle* handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return;
    NSMutableData* pending = [NSMutableData data];
    BOOL stop = NO;
    while (!stop) {
        @autoreleasepool {
            NSData* chunk = [handle readDataOfLength:64 * 1024];
            if (!chunk.length) break;
            [pending appendData:chunk];
            const uint8_t* bytes = pending.bytes;
            NSUInteger start = 0;
            for (NSUInteger index = 0; index < pending.length && !stop; index++) {
                if (bytes[index] != '\n') continue;
                NSData* line = [pending subdataWithRange:NSMakeRange(start, index - start)];
                start = index + 1;
                if (!line.length) continue;
                id object = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
                if ([object isKindOfClass:NSDictionary.class]) stop = !block((NSDictionary*)object);
            }
            if (start) [pending replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
            /* One unterminated line must not grow without bound. */
            if (pending.length > 8 * 1024 * 1024) [pending setLength:0];
        }
    }
    if (pending.length && !stop) {
        id object = [NSJSONSerialization JSONObjectWithData:pending options:0 error:NULL];
        if ([object isKindOfClass:NSDictionary.class]) block((NSDictionary*)object);
    }
    [handle closeFile];
}

/* Segment times count from the live runtime's own start. Each start event says
 * where that runtime sat on the recording, so turning translation on mid-call
 * (or off and on again) still lands on the right turns. Events written before
 * the field existed read as the recording's beginning. */
static bool add_saved_translation(void* context, const ascolto_live_archive_row_t* row) {
    NSMutableArray* segments = (__bridge NSMutableArray*)context;
    if (row->start_s < 0 || row->end_s < 0 || !*row->translation) return true;
    @autoreleasepool {
        NSString* body = [[NSString stringWithUTF8String:row->translation]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!body.length) return true;
        AscoltoCallTranslation* segment = [AscoltoCallTranslation new];
        segment.startMS = llround(row->start_s * 1000);
        segment.endMS = llround(row->end_s * 1000);
        segment.channel = row->mic ? @"MIC" : @"SYS";
        segment.text = body;
        [segments addObject:segment];
    }
    return segments.count < 200000;
}

static NSArray<AscoltoCallTranslation*>* load_translations(NSString* path, BOOL* truncated) {
    NSMutableArray* segments = [NSMutableArray array];
    ascolto_live_archive_read(path.fileSystemRepresentation, add_saved_translation, (__bridge void*)segments);
    if (truncated) *truncated = segments.count >= 200000;
    return segments;
}

/* Each channel has its own clock-ordered stream. Historical events without a
 * channel were produced by the system-audio worker. Simultaneous speakers
 * must never compete for the same translation. */
static void pair_translations(NSArray<AscoltoCallTurn*>* turns,
                              NSArray<AscoltoCallTranslation*>* segments) {
    for (NSString* channel in @[@"MIC", @"SYS"]) {
        NSMutableArray<AscoltoCallTurn*>* ordered = [NSMutableArray array];
        for (AscoltoCallTurn* turn in turns)
            if ([turn.channel isEqual:channel]) [ordered addObject:turn];
        if (!ordered.count) continue;
        NSMutableArray<AscoltoCallTranslation*>* captions = [NSMutableArray array];
        for (AscoltoCallTranslation* segment in segments)
            if ([segment.channel isEqual:channel]) [captions addObject:segment];
        [captions sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(AscoltoCallTranslation* a, AscoltoCallTranslation* b) {
            return a.startMS == b.startMS ? NSOrderedSame : a.startMS < b.startMS ? NSOrderedAscending : NSOrderedDescending;
        }];
        /* Canonical turns come from ORDER BY start_ms,id. */
        NSUInteger low = 0;
        for (AscoltoCallTranslation* segment in captions) {
            while (low < ordered.count && ordered[low].endMS <= segment.startMS) low++;
            AscoltoCallTurn* best = nil;
            int64_t bestOverlap = 0;
            for (NSUInteger index = low; index < ordered.count; index++) {
                AscoltoCallTurn* turn = ordered[index];
                if (turn.startMS >= segment.endMS) break;
                int64_t overlap = MIN(turn.endMS, segment.endMS) - MAX(turn.startMS, segment.startMS);
                if (overlap > bestOverlap) {
                    best = turn;
                    bestOverlap = overlap;
                }
            }
            if (best) best.translation = best.translation.length
                ? [best.translation stringByAppendingFormat:@" %@", segment.text] : segment.text;
        }
    }
}

static NSString* column(sqlite3_stmt* statement, int index) {
    const unsigned char* text = sqlite3_column_text(statement, index);
    return text ? [NSString stringWithUTF8String:(const char*)text] : nil;
}

/* The optional cloud transcription writes one record per request beside the
 * local transcript. It belongs to this same call, so the detail reads it as a
 * second reading of the recording instead of a new call. */
static NSArray<AscoltoCallTurn*>* load_cloud_turns(NSString* path, NSString** model) {
    NSMutableArray<AscoltoCallTurn*>* turns = [NSMutableArray array];
    __block NSString* foundModel = *model;
    for_each_json_line(path, ^BOOL(NSDictionary* entry) {
        NSString* event = [entry[@"event"] isKindOfClass:NSString.class] ? entry[@"event"] : nil;
        if (![event isEqual:@"cloud_transcription"]) return YES;
        NSString* body = [entry[@"text"] isKindOfClass:NSString.class]
            ? [(NSString*)entry[@"text"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
        id start = entry[@"start_s"], end = entry[@"end_s"];
        if (!body.length || ![start isKindOfClass:NSNumber.class] || ![end isKindOfClass:NSNumber.class]) return YES;
        AscoltoCallTurn* turn = [AscoltoCallTurn new];
        turn.channel = [entry[@"channel"] isKindOfClass:NSString.class] ? entry[@"channel"] : @"";
        NSString* speaker = [entry[@"speaker"] isKindOfClass:NSString.class] ? entry[@"speaker"] : @"";
        turn.speakerLabel = speaker.length ? speaker : turn.channel;
        turn.others = [turn.channel caseInsensitiveCompare:@"SYS"] == NSOrderedSame;
        turn.startMS = (int64_t)llround([start doubleValue] * 1000.0);
        turn.endMS = (int64_t)llround([end doubleValue] * 1000.0);
        turn.text = body;
        if (!foundModel.length && [entry[@"model"] isKindOfClass:NSString.class]) foundModel = entry[@"model"];
        [turns addObject:turn];
        /* The detail stays bounded; a silent stop would hide the rest. */
        return turns.count < 40000;
    });
    if (model) *model = foundModel;
    return turns;
}

/* Between the end of capture and a ready call: the post-call job waits, then
 * transcribes (a sealed sample count gives its share), then the audio archive
 * is compressed. A job that failed or was cancelled is not processing; the
 * Activity tab owns that state. */
static void ascolto_record_processing(AscoltoCallRecord* record, NSString* job, int64_t processed,
                                      int64_t total, NSString* audio) {
    record.audioSaveFailed = [audio isEqual:@"failed"];
    record.processingStage = @"";
    record.processingPercent = 0;
    if ([job isEqual:@"queued"]) {
        record.processingStage = @"queued";
    } else if ([job isEqual:@"running"]) {
        record.processingStage = @"transcribing";
        if (total > 0) record.processingPercent = (NSInteger)MIN(99, MAX(0, processed * 100 / total));
    } else if ([audio isEqual:@"pending"] && ![job isEqual:@"recording"]) {
        record.processingStage = @"compressing";
    }
}


static void search_fold(sqlite3_context* context, int argc, sqlite3_value** values) {
    (void)argc;
    @autoreleasepool {
        const unsigned char* text = sqlite3_value_text(values[0]);
        NSString* folded = text ? [NSString stringWithUTF8String:(const char*)text].lowercaseString : @"";
        sqlite3_result_text(context, folded.UTF8String, -1, SQLITE_TRANSIENT);
    }
}

static void search_description(sqlite3_context* context, int argc, sqlite3_value** values) {
    (void)argc;
    @autoreleasepool {
        const unsigned char* title = sqlite3_value_text(values[0]);
        NSString* name = title && *title ? [NSString stringWithUTF8String:(const char*)title] : ASTR(@"Unknown call");
        NSDate* date = [NSDate dateWithTimeIntervalSince1970:sqlite3_value_int64(values[1]) / 1000.0];
        NSMutableString* text = [NSMutableString stringWithString:name];
        NSArray* formatters = (__bridge NSArray*)sqlite3_user_data(context);
        for (NSDateFormatter* formatter in formatters) [text appendFormat:@" %@", [formatter stringFromDate:date]];
        NSCalendar* calendar = NSCalendar.currentCalendar;
        if ([calendar isDateInToday:date]) [text appendFormat:@" %@", ASTR(@"Today")];
        if ([calendar isDateInYesterday:date]) [text appendFormat:@" %@", ASTR(@"Yesterday")];
        sqlite3_result_text(context, text.lowercaseString.UTF8String, -1, SQLITE_TRANSIENT);
    }
}

static NSArray<NSDateFormatter*>* search_date_formats(void) {
    NSDateFormatter* medium = [NSDateFormatter new]; medium.dateStyle = NSDateFormatterMediumStyle;
    NSDateFormatter* shortDate = [NSDateFormatter new]; shortDate.dateStyle = NSDateFormatterShortStyle;
    NSDateFormatter* time = [NSDateFormatter new]; time.timeStyle = NSDateFormatterShortStyle;
    NSDateFormatter* weekday = [NSDateFormatter new];
    weekday.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"EEEE" options:0 locale:nil];
    return @[medium, shortDate, time, weekday];
}

/* Shared by the search and version picker. A job may still be writing a child
 * session, even though its session row already says completed. */
#define COMPLETED_READING "s.state='completed' AND NOT EXISTS (SELECT 1 FROM native_transcription_jobs j WHERE j.session_id=s.id AND j.state!='completed')"
#define SOURCE_SESSION "CASE WHEN json_valid(s.metadata_json) THEN json_extract(s.metadata_json,'$.native_transcription_source_session') END"

static NSString* preferred_recap(sqlite3* db, int64_t session, BOOL* provisional) {
    sqlite3_stmt* q = NULL;
    NSString* path = nil;
    const char* sql = "SELECT a.path,coalesce(j.phase,'final')='provisional' AS provisional"
        " FROM artifacts a LEFT JOIN recap_jobs j ON j.id=a.recap_job_id AND j.session_id=a.session_id"
        " WHERE a.session_id=?1 AND a.kind='recap_md' AND a.state='ready'"
        " AND (a.recap_job_id IS NULL OR (j.task='recap' AND j.status='completed'))"
        " ORDER BY provisional,a.created_at_ms DESC,a.id DESC";
    if (sqlite3_prepare_v2(db, sql, -1, &q, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(q, 1, session);
        while (sqlite3_step(q) == SQLITE_ROW) {
            NSString* candidate = column(q, 0);
            if (![NSFileManager.defaultManager isReadableFileAtPath:candidate]) continue;
            path = candidate;
            if (provisional) *provisional = sqlite3_column_int(q, 1) != 0;
            break;
        }
    }
    sqlite3_finalize(q);
    return path;
}

static void load_calls(NSString* config, NSString* search, AscoltoCallRecord* after, NSInteger limit, int64_t sessionID,
                       void (^completion)(NSArray<AscoltoCallRecord*>*, BOOL)) {
    NSMutableArray<AscoltoCallRecord*>* records = [NSMutableArray array];
    BOOL more = NO;
    sqlite3* db = open_history_database(config);
    if (db) {
        NSArray* terms = [[search.lowercaseString componentsSeparatedByCharactersInSet:
                           NSCharacterSet.whitespaceAndNewlineCharacterSet] filteredArrayUsingPredicate:
                          [NSPredicate predicateWithFormat:@"length > 0"]];
        /* The normal list only touches one page. During search SQLite compares
         * each term against the metadata or the turns of one reading. The id
         * returned with the row is the transcript the user can actually open. */
        const char* plain =
            "WITH page(id,matched) AS (SELECT s.id,0 FROM sessions s WHERE (" SOURCE_SESSION ") IS NULL"
            " AND (?2 IS NULL OR (s.started_at_ms,s.id)<(?2,?3)) ORDER BY s.started_at_ms DESC,s.id DESC LIMIT ?4) ";
        const char* filtered =
            "WITH words(term) AS MATERIALIZED (SELECT value FROM json_each(?1)),"
            " readings(owner,version) AS MATERIALIZED (SELECT coalesce(" SOURCE_SESSION ",s.id),s.id FROM sessions s"
            " WHERE (" SOURCE_SESSION ") IS NULL OR (" COMPLETED_READING ")),"
            " candidates AS MATERIALIZED (SELECT s.id,s.started_at_ms,archive_description("
            " coalesce(nullif(s.call_title,''),nullif(s.meeting_title,''),s.source_app,''),s.started_at_ms) description"
            " FROM sessions s WHERE (" SOURCE_SESSION ") IS NULL AND (?2 IS NULL OR (s.started_at_ms,s.id)<(?2,?3))),"
            " matches AS MATERIALIZED (SELECT p.id,p.started_at_ms, CASE WHEN NOT EXISTS (SELECT 1 FROM words"
            " WHERE instr(p.description,term)=0) THEN 0 ELSE (SELECT r.version FROM readings r WHERE r.owner=p.id"
            " AND NOT EXISTS (SELECT 1 FROM words WHERE instr(p.description,term)=0 AND NOT EXISTS"
            " (SELECT 1 FROM utterances u WHERE u.session_id=r.version AND instr(archive_fold(u.text),term)>0))"
            " ORDER BY (r.version=r.owner) DESC,r.version DESC LIMIT 1) END matched FROM candidates p),"
            " page AS (SELECT id,matched FROM matches WHERE matched IS NOT NULL ORDER BY started_at_ms DESC,id DESC LIMIT ?4) ";
        NSArray* __attribute__((objc_precise_lifetime)) formats = nil;
        if (terms.count) {
            formats = search_date_formats();
            sqlite3_create_function(db, "archive_description", 2, SQLITE_UTF8, (__bridge void*)formats, search_description, NULL, NULL);
            sqlite3_create_function(db, "archive_fold", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, NULL, search_fold, NULL, NULL);
        }
        const char* sql =
            "SELECT s.id,s.started_at_ms,s.ended_at_ms,s.state,"
            "coalesce(nullif(s.call_title,''),nullif(s.meeting_title,''),s.source_app,''),"
            "(SELECT count(*) FROM speakers p WHERE p.session_id=s.id),"
            "(SELECT a.path FROM artifacts a WHERE a.session_id=s.id AND a.kind='transcript_md' AND a.state='ready' ORDER BY a.id DESC LIMIT 1),"
            "(SELECT u.text FROM utterances u WHERE u.session_id=s.id ORDER BY u.start_ms DESC LIMIT 1),"
            "page.matched,s.legacy_source,"
            /* The call's own post-call job and its audio archive: the card
               says where the call is between the end of capture and ready. */
            "(SELECT j.state FROM native_transcription_jobs j WHERE j.session_id=s.id),"
            "(SELECT j.processed_frames FROM native_transcription_jobs j WHERE j.session_id=s.id),"
            "(SELECT j.sample_count FROM native_transcription_jobs j WHERE j.session_id=s.id),"
            ASCOLTO_AUDIO_STATE_SQL " "
            "FROM page JOIN sessions s ON s.id=page.id ORDER BY s.started_at_ms DESC,s.id DESC";
        const char* byID = "WITH page(id,matched) AS (SELECT s.id,0 FROM sessions s WHERE s.id=?5 AND (" SOURCE_SESSION ") IS NULL) ";
        NSString* query = [@(sessionID ? byID : terms.count ? filtered : plain) stringByAppendingString:@(sql)];
        sqlite3_stmt* statement = NULL;
        if (sqlite3_prepare_v2(db, query.UTF8String, -1, &statement, NULL) == SQLITE_OK) {
            if (terms.count) {
                NSData* json = [NSJSONSerialization dataWithJSONObject:terms options:0 error:NULL];
                sqlite3_bind_text(statement, 1, json.bytes, (int)json.length, SQLITE_TRANSIENT);
            }
            if (after) {
                sqlite3_bind_int64(statement, 2, llround(after.started.timeIntervalSince1970 * 1000));
                sqlite3_bind_int64(statement, 3, after.sessionID);
            }
            if (sessionID) sqlite3_bind_int64(statement, 5, sessionID);
            else sqlite3_bind_int64(statement, 4, limit + 1);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                if ((NSInteger)records.count == limit) { more = YES; break; }
                AscoltoCallRecord* record = [AscoltoCallRecord new];
                record.sessionID = sqlite3_column_int64(statement, 0);
                record.started = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)sqlite3_column_int64(statement, 1) / 1000.0];
                if (sqlite3_column_type(statement, 2) != SQLITE_NULL)
                    record.ended = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)sqlite3_column_int64(statement, 2) / 1000.0];
                record.machineState = column(statement, 3) ?: @"completed";
                NSString* title = column(statement, 4);
                record.title = title.length ? title : AscoltoText(@"Unknown call");
                record.failed = [record.machineState isEqual:@"failed"];
                record.participants = sqlite3_column_int(statement, 5);
                NSString* transcript = column(statement, 6);
                if (transcript.length && [NSFileManager.defaultManager isReadableFileAtPath:transcript])
                    record.transcriptPath = transcript;
                BOOL provisional = NO;
                record.recapPath = preferred_recap(db, record.sessionID, &provisional);
                record.recapProvisional = provisional;
                record.snippet = column(statement, 7);
                record.matchedTranscriptID = sqlite3_column_int64(statement, 8);
                NSString* legacy = column(statement, 9);
                ascolto_record_processing(record, column(statement, 10), sqlite3_column_int64(statement, 11),
                                          sqlite3_column_int64(statement, 12), column(statement, 13));
                NSString* folder = (legacy ?: transcript).stringByDeletingLastPathComponent;
                if ([legacy.lastPathComponent isEqual:@"transcript.jsonl"] && [folder.lastPathComponent isEqual:@"Data"])
                    folder = folder.stringByDeletingLastPathComponent;
                record.folderPath = folder;
                if (!record.folderPath.length && record.recapPath.length)
                    record.folderPath = record.recapPath.stringByDeletingLastPathComponent;
                if (record.folderPath.length) {
                    NSString* live = [record.folderPath stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
                    if ([NSFileManager.defaultManager isReadableFileAtPath:live]) {
                        record.translationPath = live;
                        /* The header exists before any turn: count real captions so
                           an empty file cannot report a completed translation. */
                        int ok = 0, unavailable = 0;
                        ascolto_live_translation_summary(live.fileSystemRepresentation, &ok, &unavailable);
                        record.translationTurns = ok;
                        record.translationUnavailable = unavailable;
                    }
                }
                [records addObject:record];
            }
            sqlite3_finalize(statement);
        }
        sqlite3_close(db);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(records, more);
    });
}

void AscoltoLoadCallPage(NSString* configPath, NSString* search, AscoltoCallRecord* after,
                         NSInteger limit, void (^completion)(NSArray<AscoltoCallRecord*>*, BOOL)) {
    if (!completion) return;
    if (!configPath.length || limit < 1) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], NO); });
        return;
    }
    NSString* config = [configPath copy];
    NSString* query = [search copy] ?: @"";
    dispatch_async(history_queue(), ^{ load_calls(config, query, after, limit, 0, completion); });
}

void AscoltoLoadCallByID(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallRecord*)) {
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{
        load_calls(config, @"", nil, 1, sessionID, ^(NSArray<AscoltoCallRecord*>* records, BOOL more) {
            (void)more;
            completion(records.firstObject);
        });
    });
}

void AscoltoLoadImageNotificationInfo(NSString* config, int64_t sessionID, int64_t imageID,
                                      void (^completion)(NSString* title, NSString* path)) {
    dispatch_async(history_queue(), ^{
        sqlite3* db = open_history_database(config);
        sqlite3_stmt* q = NULL;
        NSString* title = nil;
        NSString* path = nil;
        const char* sql = "SELECT coalesce(nullif(s.call_title,''),nullif(s.meeting_title,''),s.source_app),i.path"
            " FROM call_images i JOIN sessions s ON s.id=i.session_id WHERE i.session_id=?1 AND i.id=?2";
        if (db && sqlite3_prepare_v2(db, sql, -1, &q, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(q, 1, sessionID);
            sqlite3_bind_int64(q, 2, imageID);
            if (sqlite3_step(q) == SQLITE_ROW) {
                title = column(q, 0);
                path = column(q, 1);
            }
        }
        sqlite3_finalize(q);
        if (db) sqlite3_close(db);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(title, path); });
    });
}

static void load_detail(NSString* config, int64_t sessionID, int64_t wantedVersion,
                        void (^completion)(AscoltoCallDetail*)) {
    AscoltoCallDetail* detail = [AscoltoCallDetail new];
    detail.versions = @[];
    detail.shownSessionID = sessionID;
    detail.speakerLabels = @[];
    detail.speakerChannels = @[];
    detail.attendees = @[];
    detail.turns = @[];
    detail.artifacts = @{};
    detail.language = @"";
    detail.transcriptionModelID = @"";
    detail.localTranscriptionState = @"";
    detail.localTranscriptionModelID = @"";
    detail.localTranscriptionError = @"";
    detail.localTranscriptionLanguage = @"";
    detail.cloudTranscriptionProvider = @"";
    detail.cloudTranscriptionModelID = @"";
    detail.cloudResultModel = @"";
    detail.cloudTurns = @[];
    sqlite3* db = open_history_database(config);
    if (db) {
        sqlite3_stmt* statement = NULL;
        /* The per-call cloud action needs a saved selection and the explicit
         * upload consent, both of which live in the transcription row. */
        const char* cloudPreferences =
            "SELECT p.cloud_audio_opt_in,coalesce(pr.display_name,''),coalesce(p.model_id,''),"
            " coalesce(c.provider_code,'')"
            " FROM transcription_preferences p"
            " LEFT JOIN ai_connections c ON c.id=p.connection_id"
            " LEFT JOIN providers pr ON pr.code=c.provider_code"
            " WHERE p.id=1";
        if (sqlite3_prepare_v2(db, cloudPreferences, -1, &statement, NULL) == SQLITE_OK) {
            if (sqlite3_step(statement) == SQLITE_ROW) {
                detail.cloudTranscriptionAllowed = sqlite3_column_int(statement, 0) != 0;
                detail.cloudTranscriptionProvider = column(statement, 1) ?: @"";
                detail.cloudTranscriptionModelID = column(statement, 2) ?: @"";
                detail.cloudTranscriptionProviderCode = column(statement, 3) ?: @"";
            }
            sqlite3_finalize(statement);
        }
        statement = NULL;
        /* Completed readings with turns are versions, whether a local job or an
         * import produced them; the newest is shown unless another was asked for. */
        NSMutableArray<AscoltoTranscriptVersion*>* versions = [NSMutableArray array];
        if (sqlite3_prepare_v2(db,
            "SELECT s.id,coalesce(j.model_id,''),coalesce(j.queued_at_ms,s.started_at_ms) AS created FROM sessions s"
            " LEFT JOIN native_transcription_jobs j ON j.session_id=s.id"
            " WHERE (" SOURCE_SESSION ")=?1 AND (" COMPLETED_READING ")"
            " AND EXISTS(SELECT 1 FROM utterances u WHERE u.session_id=s.id)"
            " ORDER BY created,s.id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                AscoltoTranscriptVersion* version = [AscoltoTranscriptVersion new];
                version.sessionID = sqlite3_column_int64(statement, 0);
                version.modelID = column(statement, 1) ?: @"";
                version.created = [NSDate dateWithTimeIntervalSince1970:sqlite3_column_int64(statement, 2) / 1000.0];
                [versions addObject:version];
            }
            sqlite3_finalize(statement);
        }
        statement = NULL;
        if (versions.count) {
            detail.shownSessionID = versions.lastObject.sessionID;
            for (AscoltoTranscriptVersion* version in versions)
                if (version.sessionID == wantedVersion) detail.shownSessionID = wantedVersion;
            if (wantedVersion == sessionID) detail.shownSessionID = sessionID;
            AscoltoTranscriptVersion* original = [AscoltoTranscriptVersion new];
            original.sessionID = sessionID;
            original.original = YES;
            original.modelID = @"";
            [versions insertObject:original atIndex:0];
        }
        /* Model, language and turns follow the shown version; the session
         * state, jobs and attendees stay the call's own. */
        const char* sql =
            "SELECT coalesce(nullif((SELECT json_extract(m.metadata_json,'$.local_model') FROM sessions m"
            "  WHERE m.id=?2 AND json_valid(m.metadata_json)),''),"
            " (SELECT nullif(json_extract(u.metadata_json,'$.local_model'),'') FROM utterances u"
            "  WHERE u.session_id=?2 AND json_valid(u.metadata_json) ORDER BY u.id DESC LIMIT 1),''),"
            "(SELECT u.language FROM utterances u WHERE u.session_id=?2 AND u.language IS NOT NULL"
            " AND u.language<>'' ORDER BY u.id DESC LIMIT 1),"
            "(SELECT count(*) FROM utterances u WHERE u.session_id=?2),"
            "s.state,coalesce(s.capture_backend,''),"
            "(SELECT count(*) FROM native_transcription_jobs j WHERE j.session_id=s.id"
            " AND j.state IN ('recording','queued','running')),"
            "(SELECT count(*) FROM sessions c JOIN native_transcription_jobs j ON j.session_id=c.id"
            " WHERE CASE WHEN json_valid(c.metadata_json) THEN"
            " json_extract(c.metadata_json,'$.native_transcription_source_session') END=s.id"
            " AND j.state IN ('recording','queued','running')),"
            "coalesce(json_extract(s.metadata_json,'$.attendees'),''),"
            "coalesce(nullif(json_extract(s.metadata_json,'$.local_model'),''),"
            " (SELECT nullif(json_extract(u.metadata_json,'$.local_model'),'') FROM utterances u"
            "  WHERE u.session_id=s.id AND json_valid(u.metadata_json) ORDER BY u.id DESC LIMIT 1),'')"
            " FROM sessions s WHERE s.id=?1";
        NSString* sessionState = @"";
        NSString* captureBackend = @"";
        NSInteger activeJobs = 0;
        if (sqlite3_prepare_v2(db, sql, -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            sqlite3_bind_int64(statement, 2, (sqlite3_int64)detail.shownSessionID);
            if (sqlite3_step(statement) == SQLITE_ROW) {
                detail.transcriptionModelID = column(statement, 0) ?: @"";
                if (versions.count) versions.firstObject.modelID = column(statement, 8) ?: @"";
                detail.language = column(statement, 1) ?: @"";
                detail.turnCount = sqlite3_column_int(statement, 2);
                sessionState = column(statement, 3) ?: @"";
                captureBackend = column(statement, 4) ?: @"";
                activeJobs = sqlite3_column_int(statement, 5) + sqlite3_column_int(statement, 6);
                detail.attendees = speaker_suggestions(column(statement, 7));
            }
            sqlite3_finalize(statement);
        }
        detail.versions = versions;
        /* A version names its model on its job even when its metadata does not. */
        for (AscoltoTranscriptVersion* version in versions)
            if (!version.original && version.sessionID == detail.shownSessionID && !detail.transcriptionModelID.length)
                detail.transcriptionModelID = version.modelID;
        /* The newest local transcription, whether the original job or a
         * retranscription version created later for this same call. */
        const char* jobs =
            "SELECT j.state,j.model_id,coalesce(j.error_code,''),j.language,j.queued_at_ms"
            " FROM native_transcription_jobs j WHERE j.session_id=?1"
            " UNION ALL"
            " SELECT j.state,j.model_id,coalesce(j.error_code,''),j.language,j.queued_at_ms"
            " FROM sessions v JOIN native_transcription_jobs j ON j.session_id=v.id"
            " WHERE CASE WHEN json_valid(v.metadata_json) THEN"
            " json_extract(v.metadata_json,'$.native_transcription_source_session') END=?1"
            " ORDER BY 5 DESC LIMIT 1";
        if (sqlite3_prepare_v2(db, jobs, -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            if (sqlite3_step(statement) == SQLITE_ROW) {
                detail.localTranscriptionState = column(statement, 0) ?: @"";
                detail.localTranscriptionModelID = column(statement, 1) ?: @"";
                detail.localTranscriptionError = column(statement, 2) ?: @"";
                detail.localTranscriptionLanguage = column(statement, 3) ?: @"";
            }
            sqlite3_finalize(statement);
        }
        NSMutableArray<NSString*>* labels = [NSMutableArray array];
        NSMutableArray<NSString*>* channels = [NSMutableArray array];
        if (sqlite3_prepare_v2(db, "SELECT label,channel FROM speakers WHERE session_id=?1 ORDER BY channel,id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)detail.shownSessionID);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                NSString* label = column(statement, 0);
                if (!label.length) continue;
                [labels addObject:label];
                [channels addObject:column(statement, 1) ?: @""];
            }
            sqlite3_finalize(statement);
        }
        detail.speakerLabels = labels;
        detail.speakerChannels = channels;
        NSMutableArray<AscoltoCallTurn*>* turns = [NSMutableArray array];
        if (sqlite3_prepare_v2(db,
            "SELECT coalesce(sp.label,u.channel),u.start_ms,u.end_ms,u.text,u.channel,u.id,"
            " (SELECT e.before_value FROM utterance_edits e WHERE e.utterance_id=u.id AND e.field='text' ORDER BY e.id LIMIT 1),"
            " (SELECT e.before_value FROM utterance_edits e WHERE e.utterance_id=u.id AND e.field='speaker' ORDER BY e.id LIMIT 1),"
            " (SELECT e.author FROM utterance_edits e WHERE e.utterance_id=u.id ORDER BY e.id DESC LIMIT 1),"
            " (SELECT e.at_ms FROM utterance_edits e WHERE e.utterance_id=u.id ORDER BY e.id DESC LIMIT 1)"
            " FROM utterances u LEFT JOIN speakers sp ON sp.id=u.speaker_id"
            " WHERE u.session_id=?1 ORDER BY u.start_ms,u.id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)detail.shownSessionID);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                NSString* text = [(column(statement, 3) ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (!text.length) continue;
                AscoltoCallTurn* turn = [AscoltoCallTurn new];
                turn.speakerLabel = column(statement, 0) ?: @"";
                turn.channel = column(statement, 4) ?: @"";
                turn.startMS = sqlite3_column_int64(statement, 1);
                turn.endMS = sqlite3_column_int64(statement, 2);
                turn.text = text;
                NSString* channel = column(statement, 4) ?: @"";
                turn.others = [channel caseInsensitiveCompare:@"SYS"] == NSOrderedSame;
                turn.utteranceID = sqlite3_column_int64(statement, 5);
                NSString* originalText = column(statement, 6);
                NSString* originalSpeaker = column(statement, 7);
                turn.translationStale = originalText && ![originalText isEqual:column(statement, 3)];
                turn.corrected = turn.translationStale || (originalSpeaker && ![originalSpeaker isEqual:turn.speakerLabel]);
                turn.lastEditAuthor = column(statement, 8);
                if (sqlite3_column_type(statement, 9) != SQLITE_NULL)
                    turn.lastEditDate = [NSDate dateWithTimeIntervalSince1970:sqlite3_column_int64(statement, 9) / 1000.0];
                if (turn.corrected) detail.correctionCount++;
                [turns addObject:turn];
            }
            sqlite3_finalize(statement);
        }
        detail.turns = turns;
        NSMutableDictionary<NSString*, NSString*>* artifacts = [NSMutableDictionary dictionary];
        NSString* recapPath = preferred_recap(db, sessionID, NULL);
        NSString* transcriptPath = nil;
        if (sqlite3_prepare_v2(db, "SELECT kind,path FROM artifacts WHERE session_id=?1 AND state='ready' ORDER BY id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                NSString* kind = column(statement, 0);
                NSString* path = column(statement, 1);
                if (!kind.length || !path.length) continue;
                artifacts[kind] = path;
                /* The latest attempt may have left no file; read the newest
                 * one that is actually there, like the details column. */
                if ([kind isEqual:@"transcript_md"] && [NSFileManager.defaultManager isReadableFileAtPath:path]) transcriptPath = path;
            }
            sqlite3_finalize(statement);
        }
        if (recapPath) artifacts[@"recap_md"] = recapPath;
        else [artifacts removeObjectForKey:@"recap_md"];
        /* Another version shows its own transcript file. */
        if (detail.shownSessionID != sessionID) {
            transcriptPath = nil;
            statement = NULL;
            if (sqlite3_prepare_v2(db, "SELECT path FROM artifacts WHERE session_id=?1 AND kind='transcript_md' AND state='ready' ORDER BY id DESC", -1, &statement, NULL) == SQLITE_OK) {
                sqlite3_bind_int64(statement, 1, detail.shownSessionID);
                while (sqlite3_step(statement) == SQLITE_ROW) {
                    NSString* candidate = column(statement, 0);
                    if ([NSFileManager.defaultManager isReadableFileAtPath:candidate]) { transcriptPath = candidate; break; }
                }
            }
            sqlite3_finalize(statement);
        }
        detail.artifacts = artifacts;
        NSMutableArray<AscoltoCallImage*>* images = [NSMutableArray array];
        if (sqlite3_prepare_v2(db, "SELECT id,path,offset_ms,source FROM call_images WHERE session_id=?1"
            " ORDER BY offset_ms,id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                NSString* path = column(statement, 1);
                if (!path.length || ![NSFileManager.defaultManager isReadableFileAtPath:path]) continue;
                AscoltoCallImage* image = [AscoltoCallImage new];
                image.imageID = sqlite3_column_int64(statement, 0);
                image.path = path;
                image.offsetMS = sqlite3_column_int64(statement, 2);
                image.source = column(statement, 3) ?: @"";
                [images addObject:image];
            }
            sqlite3_finalize(statement);
        }
        detail.images = images;
        /* Older recaps used the original transcript and did not store its revision. */
        const char* recapRevision =
            "SELECT CASE WHEN r.job_id IS NOT NULL THEN r.source_session_id!=?2 OR r.edit_revision!="
            " (SELECT coalesce(max(id),0) FROM utterance_edits WHERE session_id=?2 AND author='user')"
            " ELSE ?2!=?1 OR (SELECT max(at_ms) FROM utterance_edits WHERE session_id=?2 AND author='user')"
            " > coalesce(j.queued_at_ms,a.created_at_ms) END"
            " FROM artifacts a LEFT JOIN recap_jobs j ON j.id=a.recap_job_id LEFT JOIN recap_sources r ON r.job_id=j.id"
            " WHERE a.session_id=?1 AND a.kind='recap_md' AND a.path=?3";
        if (recapPath && sqlite3_prepare_v2(db, recapRevision, -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, sessionID);
            sqlite3_bind_int64(statement, 2, detail.shownSessionID);
            sqlite3_bind_text(statement, 3, recapPath.UTF8String, -1, SQLITE_TRANSIENT);
            if (sqlite3_step(statement) == SQLITE_ROW) detail.recapStale = sqlite3_column_int(statement, 0) == 1;
            sqlite3_finalize(statement);
        }
        /* A completed cloud transcription registers its files on this same
         * session; render them under the canonical turns. */
        NSString* cloudJSONL = artifacts[@"cloud_jsonl"];
        if (cloudJSONL.length && [NSFileManager.defaultManager isReadableFileAtPath:cloudJSONL]) {
            NSString* model = @"";
            NSArray<AscoltoCallTurn*>* cloudTurns = load_cloud_turns(cloudJSONL, &model);
            detail.cloudTurns = cloudTurns;
            detail.cloudResultModel = model;
        }
        /* Re-transcription decodes the kept audio again: both channel files of
         * a recent call or the stereo archive of an older one. A Linux FLAC
         * pair belongs to a pipewire call, which the capture check excludes. */
        NSString* keptAudio = artifacts[@"audio_m4a"];
        BOOL jsonlReady = artifacts[@"transcript_jsonl"].length &&
            [NSFileManager.defaultManager isReadableFileAtPath:artifacts[@"transcript_jsonl"]];
        BOOL stereoReady = keptAudio.length && [NSFileManager.defaultManager isReadableFileAtPath:keptAudio];
        BOOL channelsReady = artifacts[@"audio_mic_flac"].length && artifacts[@"audio_sys_flac"].length &&
            [NSFileManager.defaultManager isReadableFileAtPath:artifacts[@"audio_mic_flac"]] &&
            [NSFileManager.defaultManager isReadableFileAtPath:artifacts[@"audio_sys_flac"]];
        NSMutableDictionary<NSString*, NSString*>* readable = [NSMutableDictionary dictionary];
        for (NSString* kind in artifacts) {
            NSString* path = artifacts[kind];
            if (path.length && [NSFileManager.defaultManager isReadableFileAtPath:path]) readable[kind] = path;
        }
        readable[@"transcript_md"] = transcriptPath;
        detail.readableArtifacts = readable;
        NSMutableDictionary<NSString*, NSDate*>* modified = [NSMutableDictionary dictionary];
        for (NSString* kind in @[@"transcript_md", @"recap_md"]) {
            NSString* path = readable[kind];
            if (!path) continue;
            NSDate* date = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL][NSFileModificationDate];
            if (date) modified[path] = date;
        }
        detail.modifiedDates = modified;
        detail.playbackAvailable = stereoReady || readable[@"audio_mic_flac"] || readable[@"audio_sys_flac"];
        detail.uploadInputsAvailable = jsonlReady && (stereoReady || channelsReady);
        BOOL audioKept = stereoReady || channelsReady;
        detail.canRetranscribe = audioKept && activeJobs == 0 &&
            ([sessionState isEqual:@"completed"] || [sessionState isEqual:@"failed"]) &&
            [captureBackend isEqual:@"coreaudio"];
        /* The live translation lives beside the saved transcript, not in the
         * artifacts table; it is the only file that places its words in time. */
        NSString* folder = nil;
        for (NSString* kind in @[@"transcript_md", @"recap_md", @"audio_m4a", @"audio_mic_flac", @"audio_sys_flac"]) {
            NSString* path = artifacts[kind];
            if (path.length) { folder = path.stringByDeletingLastPathComponent; break; }
        }
        NSString* translation = folder.length ? [folder stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"] : nil;
        if (translation.length && [NSFileManager.defaultManager fileExistsAtPath:translation]) {
            BOOL translationTruncated = NO;
            pair_translations(turns, load_translations(translation, &translationTruncated));
            detail.translationTruncated = translationTruncated;
            for (AscoltoCallTurn* turn in turns)
                if (turn.translation.length) { detail.translated = YES; break; }
        }
        sqlite3_close(db);
        detail.recapMarkdown = AscoltoReadPreview(recapPath, 12000);
        detail.transcriptMarkdown = AscoltoReadPreview(transcriptPath, 12000);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ completion(detail); });
}

static void dispatch_detail(NSString* configPath, int64_t sessionID, int64_t versionSessionID,
                            void (^completion)(AscoltoCallDetail* detail)) {
    if (!completion) return;
    if (!configPath.length || sessionID <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion([AscoltoCallDetail new]); });
        return;
    }
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{ load_detail(config, sessionID, versionSessionID, completion); });
}

void AscoltoLoadCallDetail(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallDetail* detail)) {
    dispatch_detail(configPath, sessionID, 0, completion);
}

void AscoltoLoadCallDetailVersion(NSString* configPath, int64_t sessionID, int64_t versionSessionID,
                                  void (^completion)(AscoltoCallDetail* detail)) {
    dispatch_detail(configPath, sessionID, versionSessionID, completion);
}

NSString* AscoltoReadPreview(NSString* path, NSUInteger maxCharacters) {
    if (!path.length) return nil;
    NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
    if (!data.length) return nil;
    NSString* text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return nil;
    if (text.length > maxCharacters) text = [[text substringToIndex:maxCharacters] stringByAppendingString:@"\n…"];
    return text;
}

/* A name another speaker on the channel already shows merges the two; the
 * stored label may differ from what the user sees ("SPEAKER_2" reads as
 * "Speaker 2"), so both readings count as the same name. */
void AscoltoRenameSpeaker(NSString* configPath, int64_t sessionID, NSString* channel,
                          NSString* label, NSString* name,
                          void (^completion)(BOOL saved)) {
    if (!completion) return;
    NSString* trimmed = [(name ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!configPath.length || sessionID <= 0 || !channel.length || !label.length || !trimmed.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    NSString* config = [configPath copy];
    NSString* speaker = [label copy];
    NSString* speakerChannel = [channel copy];
    dispatch_async(history_queue(), ^{
        BOOL saved = NO;
        BOOL unchanged = [AscoltoSpeakerName(speaker) isEqualToString:trimmed] || [speaker isEqualToString:trimmed];
        if (unchanged) {
            saved = YES;
        } else {
            NSString* mergeInto = nil;
            sqlite3* db = open_history_database(config);
            sqlite3_stmt* statement = NULL;
            if (db && sqlite3_prepare_v2(db,
                "SELECT label FROM speakers WHERE session_id=?1 AND channel=?2 ORDER BY id",
                -1, &statement, NULL) == SQLITE_OK) {
                sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
                sqlite3_bind_text(statement, 2, speakerChannel.UTF8String, -1, SQLITE_TRANSIENT);
                while (sqlite3_step(statement) == SQLITE_ROW) {
                    NSString* other = column(statement, 0);
                    if (!other.length || [other isEqual:speaker]) continue;
                    if ([AscoltoSpeakerName(other) caseInsensitiveCompare:trimmed] != NSOrderedSame &&
                        [other caseInsensitiveCompare:trimmed] != NSOrderedSame) continue;
                    mergeInto = other;
                    break;
                }
                sqlite3_finalize(statement);
            }
            if (db) sqlite3_close(db);
            saved = ascolto_storage_speaker_rename(config.UTF8String, sessionID,
                speakerChannel.UTF8String, speaker.UTF8String,
                mergeInto.length ? NULL : trimmed.UTF8String,
                mergeInto.length ? mergeInto.UTF8String : NULL) == SQLITE_OK;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(saved); });
    });
}

/* A deletion commits its file identities with the row deletion. The background
 * Trash pass can run again after process death or an unavailable volume. */
static BOOL path_is_within(NSString* path, NSString* folder) {
    return [path isEqual:folder] || [path hasPrefix:[folder stringByAppendingString:@"/"]];
}

static NSString* file_identity(NSString* path) {
    struct stat s;
    if (lstat(path.fileSystemRepresentation, &s)) return nil;
    return [NSString stringWithFormat:@"%c:%llu:%lld:%ld",
        S_ISDIR(s.st_mode) ? 'd' : 'f', (unsigned long long)s.st_ino,
        (long long)s.st_birthtimespec.tv_sec, s.st_birthtimespec.tv_nsec];
}

/* Device numbers can change after remount. A volume UUID, or the mount
 * source for network filesystems without UUIDs, identifies the archive across
 * launches. A bare mount-point directory is not the disconnected volume. */
static BOOL mounted_archive_volume(NSString* path) {
    NSArray* parts = path.pathComponents;
    if (parts.count < 3 || ![parts[1] isEqual:@"Volumes"]) return YES;
    NSURL* root = [NSURL fileURLWithPath:[@"/Volumes" stringByAppendingPathComponent:parts[2]]];
    NSNumber* isVolume = nil;
    return [root getResourceValue:&isVolume forKey:NSURLIsVolumeKey error:NULL] && isVolume.boolValue;
}

static NSString* trash_volume(NSString* path) {
    if (!mounted_archive_volume(path)) return nil;
    NSString* parent = path.stringByDeletingLastPathComponent;
    NSURL* url = [NSURL fileURLWithPath:parent];
    NSString* uuid = nil;
    if ([url getResourceValue:&uuid forKey:NSURLVolumeUUIDStringKey error:NULL] && uuid.length) return uuid;
    struct statfs fs;
    if (statfs(parent.fileSystemRepresentation, &fs)) return nil;
    return [NSString stringWithUTF8String:fs.f_mntfromname];
}

/* Include hidden files and directories. A read error makes whole-folder
 * ownership unprovable. lstat does not follow directory symlinks. */
static NSDictionary<NSString*, NSString*>* tree_snapshot(NSString* root, NSSet* permitted) {
    NSMutableDictionary* entries = [NSMutableDictionary dictionary];
    NSMutableArray* todo = [NSMutableArray arrayWithObject:root];
    while (todo.count) {
        NSString* path = todo.lastObject;
        [todo removeLastObject];
        if (permitted && ![permitted containsObject:path]) return nil;
        NSString* identity = file_identity(path);
        if (!identity) return nil;
        entries[path] = identity;
        if (![identity hasPrefix:@"d:"]) continue;
        NSArray* names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:NULL];
        if (!names) return nil;
        for (NSString* name in names) [todo addObject:[path stringByAppendingPathComponent:name]];
    }
    return entries;
}

static NSArray<NSNumber*>* deletion_family(sqlite3* db, int64_t session) {
    sqlite3_stmt* q = NULL;
    const char* query = "SELECT s.id FROM sessions s WHERE s.id=?1 OR "
        "(CASE WHEN json_valid(s.metadata_json) THEN json_extract(s.metadata_json,'$.native_transcription_source_session') END)=?1";
    if (sqlite3_prepare_v2(db, query, -1, &q, NULL) != SQLITE_OK) return nil;
    sqlite3_bind_int64(q, 1, session);
    NSMutableArray* ids = [NSMutableArray array];
    int rc;
    while ((rc = sqlite3_step(q)) == SQLITE_ROW) [ids addObject:@(sqlite3_column_int64(q, 0))];
    sqlite3_finalize(q);
    return rc == SQLITE_DONE && [ids containsObject:@(session)] ? ids : nil;
}

static BOOL collect_owned_paths(sqlite3* db, NSArray<NSNumber*>* family,
                                NSMutableSet* own, NSMutableSet* other, NSMutableSet* ready) {
    sqlite3_stmt* q = NULL;
    /* A call's images, the correction history and the Screenshots folder beside
     * its transcript are its own. A native job also records its two raw paths and the transcript at which
     * the recorder opened its two live-caption files. Imported files have no
     * such association. Empty and unknown siblings never become owned. */
    const char* sql = "SELECT session_id,path,state='ready',1 FROM artifacts UNION ALL "
        "SELECT session_id,path,0,1 FROM call_images UNION ALL "
        "SELECT session_id,substr(path,1,length(path)-length('transcript.md')) || 'transcript-edits.jsonl',0,1 "
        "FROM artifacts WHERE kind='transcript_md' AND path LIKE '%/transcript.md' UNION ALL "
        "SELECT session_id,substr(path,1,length(path)-length('transcript.md')) || 'Screenshots',0,1 "
        "FROM artifacts WHERE kind='transcript_md' AND path LIKE '%/transcript.md' UNION ALL "
        "SELECT session_id,mic_path,0,1 FROM native_transcription_jobs UNION ALL "
        "SELECT session_id,sys_path,0,1 FROM native_transcription_jobs UNION ALL "
        "SELECT a.session_id,substr(a.path,1,length(a.path)-length('transcript.md')) || 'Live-translation/' || f.name,0,1 "
        "FROM artifacts a JOIN native_transcription_jobs j ON j.session_id=a.session_id "
        "JOIN (SELECT 'live-translation.jsonl' name UNION ALL SELECT 'live-translation.md') f "
        "WHERE a.kind='transcript_md' AND a.path LIKE '%/transcript.md' AND "
        "CASE WHEN json_valid(j.metadata_json) THEN json_extract(j.metadata_json,'$.transcript_md') END=a.path UNION ALL "
        "SELECT session_id,source_path,0,0 FROM legacy_imports WHERE kind='session' AND session_id IS NOT NULL UNION ALL "
        "SELECT id,legacy_source,0,0 FROM sessions WHERE legacy_source IS NOT NULL";
    if (sqlite3_prepare_v2(db, sql, -1, &q, NULL) != SQLITE_OK) return NO;
    int rc;
    while ((rc = sqlite3_step(q)) == SQLITE_ROW) {
        NSString* path = column(q, 1);
        if (!path.isAbsolutePath) continue;
        NSString* normalized = [path.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath
                                  stringByAppendingPathComponent:path.lastPathComponent];
        BOOL ours = [family containsObject:@(sqlite3_column_int64(q, 0))];
        /* Legacy source references protect another caller's inputs without
         * turning an unregistered import source into a deletion target. */
        if (!ours || sqlite3_column_int(q, 3)) [(ours ? own : other) addObject:normalized];
        if (ours && sqlite3_column_int(q, 2)) [ready addObject:normalized];
    }
    sqlite3_finalize(q);
    return rc == SQLITE_DONE;
}

static NSDictionary* deletion_plan(sqlite3* db, NSArray<NSNumber*>* family, NSString* config, NSString* archive) {
    NSMutableSet* own = [NSMutableSet set], *other = [NSMutableSet set], *ready = [NSMutableSet set];
    if (!collect_owned_paths(db, family, own, other, ready)) return nil;
    NSMutableSet* parents = [NSMutableSet set];
    for (NSString* path in own) {
        NSString* parent = path.stringByDeletingLastPathComponent;
        while (parent.length > 1 && ![parents containsObject:parent]) {
            [parents addObject:parent];
            parent = parent.stringByDeletingLastPathComponent;
        }
    }
    NSMutableSet* permitted = [own mutableCopy];
    [permitted unionSet:parents];
    NSMutableDictionary* targets = [NSMutableDictionary dictionary];
    for (NSString* path in own) {
        if (![path.lastPathComponent isEqual:@"transcript.md"]) continue;
        NSString* folder = path.stringByDeletingLastPathComponent;
        NSNumber* isVolume = nil;
        [[NSURL fileURLWithPath:folder] getResourceValue:&isVolume forKey:NSURLIsVolumeKey error:NULL];
        if (isVolume.boolValue || folder.pathComponents.count < 3 || path_is_within(config, folder) ||
            path_is_within(NSHomeDirectory().stringByResolvingSymlinksInPath, folder) ||
            (archive.length && path_is_within(archive, folder))) continue;
        BOOL eligible = YES;
        for (NSString* foreign in other) if (path_is_within(foreign, folder)) { eligible = NO; break; }
        if (!eligible) continue;
        NSDictionary* tree = tree_snapshot(folder, permitted);
        if (!tree) continue;
        for (NSString* entry in tree) {
            /* A directory is either on the way to an owned file or owned itself,
             * like an emptied Screenshots folder. */
            BOOL directory = [tree[entry] hasPrefix:@"d:"];
            if (!(directory ? [parents containsObject:entry] || [own containsObject:entry]
                            : [own containsObject:entry])) { eligible = NO; break; }
        }
        if (eligible) targets[folder] = tree;
    }
    /* A containing qualified folder carries its child version folders too. */
    for (NSString* folder in targets.allKeys) {
        for (NSString* parent in targets.allKeys)
            if (![parent isEqual:folder] && path_is_within(folder, parent)) {
                [targets removeObjectForKey:folder]; break;
            }
    }
    for (NSString* path in own) {
        BOOL covered = NO;
        for (NSString* target in targets) if (path_is_within(path, target)) { covered = YES; break; }
        if (covered || [other containsObject:path]) continue;
        NSString* identity = file_identity(path);
        if (!identity) {
            if (errno != ENOENT && errno != ENOTDIR) return nil;
            /* An unavailable archive cannot tell us the identity of its files.
             * Keep the call visible until the owner can reconnect the volume. */
            if (!mounted_archive_volume(path)) return nil;
            if ([ready containsObject:path] && ![NSFileManager.defaultManager fileExistsAtPath:path.stringByDeletingLastPathComponent]) return nil;
            continue;
        }
        if (![identity hasPrefix:@"d:"]) targets[path] = @{path: identity};
    }
    NSMutableDictionary* plan = [NSMutableDictionary dictionary];
    for (NSString* root in targets) {
        NSString* volume = trash_volume(root);
        if (!volume) return nil;
        plan[root] = @{@"volume":volume, @"files":targets[root]};
    }
    return plan;
}

static BOOL lock_writers(sqlite3* db, NSArray<NSNumber*>* family, NSString* config, NSMutableArray* descriptors) {
    sqlite3_stmt* q = NULL;
    const char* sql = "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1 AND state NOT IN ('completed','failed')) "
        "OR EXISTS(SELECT 1 FROM native_transcription_jobs WHERE session_id=?1 AND state IN ('recording','queued','running')) "
        "OR EXISTS(SELECT 1 FROM recap_jobs WHERE session_id=?1 AND status IN ('queued','validating','running'))";
    if (sqlite3_prepare_v2(db, sql, -1, &q, NULL) != SQLITE_OK) return NO;
    BOOL idle = YES;
    NSString* base = config.stringByDeletingLastPathComponent;
    for (NSNumber* sid in family) {
        sqlite3_bind_int64(q, 1, sid.longLongValue);
        if (sqlite3_step(q) != SQLITE_ROW || sqlite3_column_int(q, 0)) { idle = NO; break; }
        sqlite3_reset(q);
        NSArray* locks = @[[NSString stringWithFormat:@"ascolto.sqlite3.retranscribe-%@.lock", sid],
            [NSString stringWithFormat:@".session-%@-recap.lock", sid], [NSString stringWithFormat:@".session-%@-transcription.lock", sid],
            [NSString stringWithFormat:@".session-%@-archive.lock", sid]];
        for (NSString* name in locks) {
            int fd = open([base stringByAppendingPathComponent:name].fileSystemRepresentation,
                          O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_RDWR, 0600);
            if (fd < 0) { idle = NO; break; }
            [descriptors addObject:@(fd)];
            if (flock(fd, LOCK_EX | LOCK_NB)) { idle = NO; break; }
        }
        if (!idle) break;
    }
    sqlite3_finalize(q);
    return idle;
}

/* Return the unchanged, still-owned target(s). A new file registered under an
 * old path is protected even when it happens to be the very same inode. */
static BOOL trash_original(NSString* root, NSDictionary* tree, NSSet* protectedPaths,
                           NSMutableArray* moved) {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* expected = tree[root];
    NSString* current = file_identity(root);
    if (!current) return errno == ENOENT && [fm fileExistsAtPath:root.stringByDeletingLastPathComponent];
    if (![current isEqual:expected] || [protectedPaths containsObject:root] || [protectedPaths containsObject:current]) return YES;
    if ([expected hasPrefix:@"d:"]) {
        NSDictionary* actual = tree_snapshot(root, nil);
        if (!actual) return NO;
        BOOL whole = [actual isEqual:tree];
        for (NSString* path in tree) {
            if ([protectedPaths containsObject:path] || [protectedPaths containsObject:tree[path]]) { whole = NO; break; }
        }
        for (NSString* path in protectedPaths) if (path.isAbsolutePath && path_is_within(path, root)) { whole = NO; break; }
        if (!whole) {
            for (NSString* path in tree) {
                if ([tree[path] hasPrefix:@"d:"] || ![actual[path] isEqual:tree[path]]) continue;
                if (!trash_original(path, @{path:tree[path]}, protectedPaths, moved)) return NO;
            }
            return YES;
        }
    }
    NSURL* result = nil;
    if (![fm trashItemAtURL:[NSURL fileURLWithPath:root] resultingItemURL:&result error:NULL]) return NO;
    if (result.path) [moved addObject:result.path];
    return YES;
}

static BOOL finish_trash(ascolto_db_t* store, NSString* key, NSMutableArray* moved, NSMutableArray* pending) {
    if (ascolto_db_begin(store)) return NO;
    sqlite3* db = ascolto_db_sqlite(store);
    sqlite3_stmt* q = NULL;
    int rc = sqlite3_prepare_v2(db, "SELECT value FROM native_settings WHERE key=?1", -1, &q, NULL);
    NSDictionary* plan = nil;
    if (!rc) {
        sqlite3_bind_text(q, 1, key.UTF8String, -1, SQLITE_TRANSIENT);
        rc = sqlite3_step(q);
        if (rc == SQLITE_ROW) {
            NSData* data = [column(q, 0) dataUsingEncoding:NSUTF8StringEncoding];
            plan = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            rc = [plan isKindOfClass:NSDictionary.class] ? SQLITE_OK : SQLITE_CORRUPT;
        } else if (rc == SQLITE_DONE) rc = SQLITE_OK;
    }
    sqlite3_finalize(q);
    NSMutableSet* livePaths = [NSMutableSet set];
    if (!rc && plan && !collect_owned_paths(db, @[], nil, livePaths, nil)) rc = SQLITE_ERROR;
    /* Case and normalization aliases may identify the same object on APFS. */
    for (NSString* path in livePaths.allObjects) {
        NSString* identity = file_identity(path);
        if (identity) [livePaths addObject:identity];
    }
    NSMutableDictionary* remaining = [NSMutableDictionary dictionary];
    if (!rc) {
        for (NSString* root in plan) {
            NSDictionary* target = plan[root];
            if (![target[@"volume"] isEqual:trash_volume(root)] ||
                !trash_original(root, target[@"files"], livePaths, moved)) {
                remaining[root] = plan[root];
                [pending addObject:root];
            }
        }
        if (remaining.count) {
            NSData* json = [NSJSONSerialization dataWithJSONObject:remaining options:0 error:NULL];
            NSString* encoded = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
            rc = encoded ? ascolto_storage_set(store, key.UTF8String, encoded.UTF8String) : SQLITE_ERROR;
        } else {
            q = NULL;
            rc = sqlite3_prepare_v2(db, "DELETE FROM native_settings WHERE key=?1", -1, &q, NULL);
            if (!rc) {
                sqlite3_bind_text(q, 1, key.UTF8String, -1, SQLITE_TRANSIENT);
                rc = sqlite3_step(q) == SQLITE_DONE ? SQLITE_OK : sqlite3_errcode(db);
            }
            sqlite3_finalize(q);
        }
    }
    if (!rc) rc = ascolto_db_commit(store);
    if (rc) ascolto_db_rollback(store);
    return rc == SQLITE_OK;
}

void AscoltoRetryPendingTrash(NSString* config, void (^completion)(NSArray<NSString*>* paths)) {
    if (!config.length || !completion) return;
    dispatch_async(history_queue(), ^{
        sqlite3* reader = open_history_database(config);
        sqlite3_stmt* q = NULL;
        NSMutableArray* keys = [NSMutableArray array], *pending = [NSMutableArray array];
        if (reader && sqlite3_prepare_v2(reader, "SELECT key FROM native_settings WHERE key GLOB 'macos.trash.*'", -1, &q, NULL) == SQLITE_OK)
            while (sqlite3_step(q) == SQLITE_ROW) [keys addObject:column(q, 0)];
        sqlite3_finalize(q);
        if (reader) sqlite3_close(reader);
        if (keys.count) {
            ascolto_db_t* store = NULL;
            if (ascolto_storage_open(config.UTF8String, &store)) [pending addObject:config.stringByDeletingLastPathComponent];
            else {
                for (NSString* key in keys)
                    if (!finish_trash(store, key, nil, pending)) [pending addObject:config.stringByDeletingLastPathComponent];
                ascolto_db_close(store);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(pending); });
    });
}

void AscoltoRenameCall(NSString* configPath, int64_t sessionID, NSString* title,
                       void (^completion)(BOOL saved)) {
    if (!completion) return;
    NSString* trimmed = [(title ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!configPath.length || sessionID <= 0 || !trimmed.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{
        BOOL saved = ascolto_storage_session_title(config.UTF8String, sessionID, trimmed.UTF8String) == SQLITE_OK;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(saved); });
    });
}

void AscoltoDeleteCall(NSString* configPath, int64_t sessionID,
                       void (^completion)(BOOL deleted, NSArray<NSString*>* trashedPaths)) {
    if (!completion) return;
    if (!configPath.length || sessionID <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @[]); });
        return;
    }
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{
        ascolto_db_t* store = NULL;
        NSMutableArray* moved = [NSMutableArray array], *locks = [NSMutableArray array];
        BOOL committed = NO;
        if (ascolto_storage_open(config.UTF8String, &store) == SQLITE_OK && !ascolto_db_begin(store)) {
            sqlite3* db = ascolto_db_sqlite(store);
            NSArray* ids = deletion_family(db, sessionID);
            NSString* key = [@"macos.trash." stringByAppendingString:NSUUID.UUID.UUIDString];
            if (ids && lock_writers(db, ids, config, locks)) {
                char archive[4096] = "";
                ascolto_storage_read_text(store, "output_dir", archive, sizeof(archive));
                NSDictionary* plan = deletion_plan(db, ids, config.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath,
                                                    @(archive).stringByResolvingSymlinksInPath);
                NSData* json = plan ? [NSJSONSerialization dataWithJSONObject:plan options:0 error:NULL] : nil;
                NSString* encoded = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
                committed = encoded && !ascolto_storage_set(store, key.UTF8String, encoded.UTF8String) &&
                    !ascolto_db_session_delete(store, sessionID) && !ascolto_db_commit(store);
            }
            if (committed) finish_trash(store, key, moved, nil);
            else ascolto_db_rollback(store);
        }
        for (NSNumber* fd in locks) close(fd.intValue);
        ascolto_db_close(store);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(committed, moved); });
    });
}

void AscoltoCorrectTurnText(NSString* configPath, int64_t utteranceID, NSString* text,
                            void (^completion)(BOOL saved)) {
    NSString* config = [configPath copy];
    NSString* value = [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    dispatch_async(history_queue(), ^{
        BOOL saved = config.length && utteranceID > 0 && value.length &&
            ascolto_storage_utterance_text(config.UTF8String, utteranceID, value.UTF8String, "user") == 0;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(saved); });
    });
}

void AscoltoMoveTurnSpeaker(NSString* configPath, int64_t utteranceID, NSString* label,
                            void (^completion)(BOOL saved, NSString* createdLabel)) {
    NSString* config = [configPath copy];
    NSString* target = [label copy];
    dispatch_async(history_queue(), ^{
        char created[256] = "";
        BOOL saved = config.length && utteranceID > 0 &&
            ascolto_storage_utterance_speaker(config.UTF8String, utteranceID,
                target.length ? target.UTF8String : NULL, "user", created, sizeof(created)) == 0;
        NSString* createdLabel = created[0] ? @(created) : nil;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(saved, createdLabel); });
    });
}

void AscoltoLoadTurnHistory(NSString* configPath, int64_t utteranceID, NSString* modelID,
                            void (^completion)(NSArray<AscoltoTurnEdit*>* edits)) {
    NSString* config = [configPath copy];
    NSString* model = modelID.length ? [modelID copy] : @"model";
    dispatch_async(history_queue(), ^{
        NSMutableArray<AscoltoTurnEdit*>* edits = [NSMutableArray array];
        sqlite3* db = open_history_database(config);
        sqlite3_stmt* statement = NULL;
        if (db && sqlite3_prepare_v2(db, "SELECT field,before_value,after_value,author,at_ms FROM utterance_edits"
            " WHERE utterance_id=?1 ORDER BY id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)utteranceID);
            NSMutableSet<NSString*>* seen = [NSMutableSet set];
            while (sqlite3_step(statement) == SQLITE_ROW) {
                NSString* field = column(statement, 0) ?: @"text";
                /* The first change of each field starts from the model's value. */
                if (![seen containsObject:field]) {
                    [seen addObject:field];
                    AscoltoTurnEdit* base = [AscoltoTurnEdit new];
                    base.field = field;
                    base.value = column(statement, 1) ?: @"";
                    base.author = model;
                    [edits addObject:base];
                }
                AscoltoTurnEdit* edit = [AscoltoTurnEdit new];
                edit.field = field;
                edit.value = column(statement, 2) ?: @"";
                edit.author = column(statement, 3) ?: @"user";
                edit.date = [NSDate dateWithTimeIntervalSince1970:sqlite3_column_int64(statement, 4) / 1000.0];
                [edits addObject:edit];
            }
            sqlite3_finalize(statement);
        }
        if (db) sqlite3_close(db);
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(edits); });
    });
}

void AscoltoAddCallImage(NSString* configPath, int64_t sessionID, NSString* path, int64_t offsetMS,
                         NSString* source, NSDate* captured, void (^completion)(int64_t imageID)) {
    NSString* config = [configPath copy];
    NSString* file = [path copy];
    NSString* kind = source.length ? [source copy] : @"dropped";
    int64_t capturedMS = captured ? (int64_t)(captured.timeIntervalSince1970 * 1000.0) : 0;
    dispatch_async(history_queue(), ^{
        int64_t image = 0;
        if (config.length && sessionID > 0 && file.length)
            ascolto_storage_image_add(config.UTF8String, sessionID, file.fileSystemRepresentation,
                                      offsetMS, kind.UTF8String, capturedMS, &image);
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(image); });
    });
}

void AscoltoMoveCallImage(NSString* configPath, int64_t imageID, int64_t offsetMS,
                          void (^completion)(BOOL saved)) {
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{
        BOOL saved = config.length && imageID > 0 &&
            ascolto_storage_image_move(config.UTF8String, imageID, offsetMS) == 0;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(saved); });
    });
}

void AscoltoRemoveCallImage(NSString* configPath, int64_t imageID, void (^completion)(BOOL removed)) {
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{
        BOOL removed = config.length && imageID > 0 &&
            ascolto_storage_image_remove(config.UTF8String, imageID) == 0;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(removed); });
    });
}
