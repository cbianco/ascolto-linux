#import "history.h"
#import "strings.h"
#import <sqlite3.h>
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

/* The live translation file is appended to for the whole call, so the detail
 * reads a bounded prefix and drops a trailing partial line. */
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
static NSArray<AscoltoCallTranslation*>* load_translations(NSString* path, BOOL* truncated) {
    NSMutableArray<AscoltoCallTranslation*>* segments = [NSMutableArray array];
    if (truncated) *truncated = NO;
    __block double offsetMS = 0;
    for_each_json_line(path, ^BOOL(NSDictionary* entry) {
        NSString* event = [entry[@"event"] isKindOfClass:NSString.class] ? entry[@"event"] : nil;
        if ([event isEqual:@"live_translation_start"]) {
            id start = entry[@"start_offset_s"];
            offsetMS = [start isKindOfClass:NSNumber.class] ? [start doubleValue] * 1000.0 : 0.0;
            return YES;
        }
        if (![event isEqual:@"live_translation"]) return YES;
        id translation = entry[@"translation"];
        if (![translation isKindOfClass:NSDictionary.class]) return YES;
        id italian = ((NSDictionary*)translation)[@"text"];
        if (![italian isKindOfClass:NSString.class]) return YES;
        NSString* body = [(NSString*)italian stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        id start = entry[@"start_s"], end = entry[@"end_s"];
        if (!body.length || ![start isKindOfClass:NSNumber.class] || ![end isKindOfClass:NSNumber.class]) return YES;
        AscoltoCallTranslation* segment = [AscoltoCallTranslation new];
        segment.startMS = (int64_t)llround([start doubleValue] * 1000.0 + offsetMS);
        segment.endMS = (int64_t)llround([end doubleValue] * 1000.0 + offsetMS);
        segment.text = body;
        [segments addObject:segment];
        /* A generous bound: a normal long call is never cut, and a pathological
           file reports that the detail stopped instead of hiding the rest. */
        if (segments.count >= 200000) {
            if (truncated) *truncated = YES;
            return NO;
        }
        return YES;
    });
    return segments;
}

/* Approved pairing rule: a translated segment belongs to the Others' turn it
 * overlaps most. A segment that overlaps none stays in the artifact only. */
static void pair_translations(NSArray<AscoltoCallTurn*>* turns,
                              NSArray<AscoltoCallTranslation*>* segments) {
    NSMutableArray<AscoltoCallTurn*>* ordered = [NSMutableArray array];
    for (AscoltoCallTurn* turn in turns) if (turn.others) [ordered addObject:turn];
    [ordered sortUsingComparator:^NSComparisonResult(AscoltoCallTurn* left, AscoltoCallTurn* right) {
        return left.startMS == right.startMS ? NSOrderedSame
             : left.startMS < right.startMS ? NSOrderedAscending : NSOrderedDescending;
    }];
    /* Both lists are in time order, so each turn is visited once: a long call
       no longer costs a full scan per caption. */
    NSUInteger low = 0;
    for (AscoltoCallTranslation* segment in segments) {
        while (low < ordered.count && ordered[low].endMS <= segment.startMS) low++;
        AscoltoCallTurn* best = nil;
        int64_t bestOverlap = 0;
        for (NSUInteger index = low; index < ordered.count; index++) {
            AscoltoCallTurn* turn = ordered[index];
            if (turn.startMS >= segment.endMS) break;
            int64_t overlap = MIN(turn.endMS, segment.endMS) - MAX(turn.startMS, segment.startMS);
            if (overlap <= 0 || overlap <= bestOverlap) continue;
            best = turn;
            bestOverlap = overlap;
        }
        if (!best) continue;
        best.translation = best.translation.length ? [best.translation stringByAppendingFormat:@" %@", segment.text]
                                                   : segment.text;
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

static void load_calls(NSString* config, NSInteger limit, void (^completion)(NSArray<AscoltoCallRecord*>*)) {
    NSMutableArray<AscoltoCallRecord*>* records = [NSMutableArray array];
    /* The list now shares the archive with rename and delete, so its connection
     * needs the same write-capable open as the detail: a read-only reader
     * cannot recreate a WAL the last writer just checkpointed away. */
    sqlite3* db = open_history_database(config);
    if (db) {
        const char* sql =
            "SELECT s.id,s.started_at_ms,s.ended_at_ms,s.state,"
            "coalesce(nullif(s.call_title,''),nullif(s.meeting_title,''),s.source_app,''),"
            "(SELECT count(*) FROM speakers p WHERE p.session_id=s.id),"
            "(SELECT a.path FROM artifacts a WHERE a.session_id=s.id AND a.kind='transcript_md' ORDER BY a.id DESC LIMIT 1),"
            /* A provisional recap is not a final summary: take the latest
               completed final job first, and fall back to a provisional file
               only when the call has no final one yet. */
            "(SELECT a.path FROM artifacts a WHERE a.session_id=s.id AND a.kind='recap_md' AND a.state='ready'"
            " AND EXISTS (SELECT 1 FROM recap_jobs j WHERE j.session_id=s.id AND j.task='recap'"
            "  AND j.phase='final' AND j.status='completed' AND (a.recap_job_id IS NULL OR a.recap_job_id=j.id))"
            " ORDER BY a.id DESC LIMIT 1),"
            "(SELECT a.path FROM artifacts a WHERE a.session_id=s.id AND a.kind='recap_md' AND a.state='ready'"
            " ORDER BY a.id DESC LIMIT 1),"
            "(SELECT u.text FROM utterances u WHERE u.session_id=s.id ORDER BY u.start_ms DESC LIMIT 1),"
            "(SELECT group_concat(u.text,' ') FROM utterances u WHERE u.session_id=s.id "
            "OR u.session_id IN (SELECT c.id FROM sessions c WHERE CASE WHEN json_valid(c.metadata_json) "
            "THEN json_extract(c.metadata_json,'$.native_transcription_source_session') END=s.id)),"
            /* The call's own post-call job and its audio archive: the card
               says where the call is between the end of capture and ready. */
            "(SELECT j.state FROM native_transcription_jobs j WHERE j.session_id=s.id),"
            "(SELECT j.processed_frames FROM native_transcription_jobs j WHERE j.session_id=s.id),"
            "(SELECT j.sample_count FROM native_transcription_jobs j WHERE j.session_id=s.id),"
            "(SELECT CASE WHEN EXISTS(SELECT 1 FROM artifacts a WHERE a.session_id=s.id AND a.state='pending'"
            " AND a.kind IN ('audio_m4a','audio_mic_flac','audio_sys_flac')) THEN 'pending' END) "
            "FROM sessions s "
            "WHERE CASE WHEN json_valid(s.metadata_json) THEN "
            "json_extract(s.metadata_json,'$.native_transcription_source_session') END IS NULL "
            "ORDER BY s.started_at_ms DESC LIMIT ?";
        sqlite3_stmt* statement = NULL;
        if (sqlite3_prepare_v2(db, sql, -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)MAX(1, limit));
            while (sqlite3_step(statement) == SQLITE_ROW) {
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
                record.transcriptPath = column(statement, 6);
                record.recapPath = column(statement, 7);
                if (!record.recapPath.length) {
                    /* No final summary yet: show the provisional one, labelled. */
                    record.recapPath = column(statement, 8);
                    record.recapProvisional = record.recapPath.length > 0;
                }
                record.snippet = column(statement, 9);
                record.transcriptText = column(statement, 10) ?: record.snippet;
                ascolto_record_processing(record, column(statement, 11), sqlite3_column_int64(statement, 12),
                                          sqlite3_column_int64(statement, 13), column(statement, 14));
                if (!record.folderPath.length && record.transcriptPath.length)
                    record.folderPath = record.transcriptPath.stringByDeletingLastPathComponent;
                if (!record.folderPath.length && record.recapPath.length)
                    record.folderPath = record.recapPath.stringByDeletingLastPathComponent;
                if (record.folderPath.length) {
                    NSString* live = [record.folderPath stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
                    if ([NSFileManager.defaultManager fileExistsAtPath:live]) {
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
        completion(records);
    });
}

void AscoltoLoadRecentCalls(NSString* configPath, NSInteger limit, void (^completion)(NSArray<AscoltoCallRecord*>* calls)) {
    if (!completion) return;
    if (!configPath.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(@[]); });
        return;
    }
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{ load_calls(config, limit, completion); });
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
        /* Completed retranscriptions with turns are readable versions; the
         * newest is shown unless the caller asked for another one. */
        NSMutableArray<AscoltoTranscriptVersion*>* versions = [NSMutableArray array];
        if (sqlite3_prepare_v2(db,
            "SELECT v.id,coalesce(j.model_id,''),j.queued_at_ms FROM sessions v"
            " JOIN native_transcription_jobs j ON j.session_id=v.id"
            " WHERE CASE WHEN json_valid(v.metadata_json) THEN"
            " json_extract(v.metadata_json,'$.native_transcription_source_session') END=?1"
            " AND j.state='completed' AND EXISTS(SELECT 1 FROM utterances u WHERE u.session_id=v.id)"
            " ORDER BY j.queued_at_ms,v.id", -1, &statement, NULL) == SQLITE_OK) {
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
        NSString* recapPath = nil;
        NSString* transcriptPath = nil;
        if (sqlite3_prepare_v2(db, "SELECT kind,path FROM artifacts WHERE session_id=?1 ORDER BY id", -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            while (sqlite3_step(statement) == SQLITE_ROW) {
                NSString* kind = column(statement, 0);
                NSString* path = column(statement, 1);
                if (!kind.length || !path.length) continue;
                artifacts[kind] = path;
                /* The latest attempt may have left no file; read the newest
                 * one that is actually there, like the details column. */
                if ([kind isEqual:@"recap_md"] && [NSFileManager.defaultManager fileExistsAtPath:path]) recapPath = path;
                if ([kind isEqual:@"transcript_md"] && [NSFileManager.defaultManager fileExistsAtPath:path]) transcriptPath = path;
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
        /* The summary predates the newest correction of the shown version. */
        if (sqlite3_prepare_v2(db, "SELECT (SELECT max(at_ms) FROM utterance_edits WHERE session_id=?2 AND author='user')"
            " > (SELECT max(created_at_ms) FROM artifacts WHERE session_id=?1 AND kind='recap_md' AND state='ready')",
            -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            sqlite3_bind_int64(statement, 2, (sqlite3_int64)detail.shownSessionID);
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
        detail.readableArtifacts = readable;
        detail.playbackAvailable = stereoReady || channelsReady;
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

void AscoltoLoadCallDetail(NSString* configPath, int64_t sessionID, void (^completion)(AscoltoCallDetail* detail)) {
    if (!completion) return;
    if (!configPath.length || sessionID <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion([AscoltoCallDetail new]); });
        return;
    }
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{ load_detail(config, sessionID, 0, completion); });
}

void AscoltoLoadCallDetailVersion(NSString* configPath, int64_t sessionID, int64_t versionSessionID,
                                  void (^completion)(AscoltoCallDetail* detail)) {
    if (!completion) return;
    if (!configPath.length || sessionID <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion([AscoltoCallDetail new]); });
        return;
    }
    NSString* config = [configPath copy];
    dispatch_async(history_queue(), ^{ load_detail(config, sessionID, versionSessionID, completion); });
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
        BOOL unchanged = [AscoltoSpeakerName(speaker) caseInsensitiveCompare:trimmed] == NSOrderedSame ||
                         [speaker caseInsensitiveCompare:trimmed] == NSOrderedSame;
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

/* A call folder is the one that holds transcript.md; Data/ and Audio/ sit below
 * it, so an artifact older than the transcript resolves from them. */
static NSString* folder_for_artifact(NSString* path) {
    NSString* parent = path.stringByDeletingLastPathComponent;
    NSString* name = parent.lastPathComponent;
    if ([name isEqual:@"Audio"] || [name isEqual:@"Data"])
        return parent.stringByDeletingLastPathComponent;
    return parent;
}

/* What a delete may move to the Trash: whole call folders, and single files
 * wherever a folder is not the call's own. Legacy archives keep several calls
 * side by side in the archive root, so a folder is only ever moved when it has
 * the per-call layout, is not (above) the archive or configuration folder and
 * holds nothing that belongs to another call. */
static BOOL path_is_within(NSString* path, NSString* folder) {
    return [path isEqual:folder] || [path hasPrefix:[folder stringByAppendingString:@"/"]];
}

/* Positive evidence for moving a whole folder: this call registered its own
 * transcript directly inside it, and nothing that belongs to nobody sits beside
 * it. A shared archive root that merely happens to contain a Data/ or Audio/
 * child is not a call folder, and its untouched files must survive a delete that
 * names one call. */
static BOOL owns_folder(NSString* folder, NSArray<NSString*>* own, NSString* configDirectory,
                        NSString* archiveRoot, NSArray<NSString*>* otherPaths) {
    if (folder.pathComponents.count < 3 || [folder isEqual:NSHomeDirectory().stringByStandardizingPath]) return NO;
    if (path_is_within(configDirectory, folder)) return NO;
    if (archiveRoot.length && path_is_within(archiveRoot, folder)) return NO;
    for (NSString* other in otherPaths)
        if (path_is_within(other, folder)) return NO;
    BOOL owns_transcript = NO;
    for (NSString* path in own)
        if ([path.stringByDeletingLastPathComponent isEqual:folder] &&
            [path.lastPathComponent isEqual:@"transcript.md"]) owns_transcript = YES;
    if (!owns_transcript) return NO;
    /* The per-call subfolders are the call's by layout; anything else in the
       folder has to be one of this call's own registered files. */
    NSDirectoryEnumerator* entries = [NSFileManager.defaultManager enumeratorAtPath:folder];
    for (NSString* entry in entries) {
        NSString* full = [folder stringByAppendingPathComponent:entry].stringByStandardizingPath;
        BOOL isDirectory = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDirectory]) continue;
        if (isDirectory) continue;
        if ([own containsObject:full]) continue;
        NSString* top = entry.pathComponents.firstObject;
        if ([top isEqual:@"Data"] || [top isEqual:@"Audio"] || [top isEqual:@"Recap-history"]) continue;
        return NO;
    }
    return YES;
}

/* Targets for one call and its local retranscription versions: folders first,
 * then the files that no moved folder already carries. */
static NSArray<NSString*>* call_trash_targets(sqlite3* db, int64_t sessionID,
                                              NSString* configDirectory, NSString* archiveRoot) {
    NSMutableSet<NSNumber*>* sessions = [NSMutableSet setWithObject:@(sessionID)];
    sqlite3_stmt* statement = NULL;
    if (sqlite3_prepare_v2(db,
        "SELECT id FROM sessions WHERE CASE WHEN json_valid(metadata_json) THEN "
        "json_extract(metadata_json,'$.native_transcription_source_session') END=?1",
        -1, &statement, NULL) != SQLITE_OK) return nil;
    sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
    while (sqlite3_step(statement) == SQLITE_ROW)
        [sessions addObject:@(sqlite3_column_int64(statement, 0))];
    sqlite3_finalize(statement);

    NSMutableArray<NSString*>* own = [NSMutableArray array];
    NSMutableArray<NSString*>* others = [NSMutableArray array];
    if (sqlite3_prepare_v2(db, "SELECT session_id,path FROM artifacts", -1, &statement, NULL) != SQLITE_OK) return nil;
    while (sqlite3_step(statement) == SQLITE_ROW) {
        NSString* path = column(statement, 1).stringByStandardizingPath;
        if (!path.length) continue;
        [([sessions containsObject:@(sqlite3_column_int64(statement, 0))] ? own : others) addObject:path];
    }
    sqlite3_finalize(statement);

    NSMutableArray<NSString*>* candidates = [NSMutableArray array];
    for (NSString* path in own) {
        NSString* folder = folder_for_artifact(path);
        if (owns_folder(folder, own, configDirectory, archiveRoot, others)) [candidates addObject:folder];
    }
    [candidates sortUsingComparator:^NSComparisonResult(NSString* left, NSString* right) {
        return left.length == right.length ? [left compare:right] : left.length < right.length ? NSOrderedAscending : NSOrderedDescending;
    }];
    [candidates addObjectsFromArray:own];
    NSMutableArray<NSString*>* targets = [NSMutableArray array];
    for (NSString* candidate in candidates) {
        BOOL covered = NO;
        for (NSString* kept in targets)
            if (path_is_within(candidate, kept)) { covered = YES; break; }
        if (covered) continue;
        BOOL isDirectory = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:candidate isDirectory:&isDirectory]) continue;
        /* A directory is moved only when it passed the ownership test, and a
         * file another call also lists stays where it is. */
        if (isDirectory && !owns_folder(candidate, own, configDirectory, archiveRoot, others)) continue;
        if (!isDirectory && [others containsObject:candidate]) continue;
        [targets addObject:candidate];
    }
    return targets;
}

/* Moves the selected paths, remembering where each one landed so a later
 * failure can put it back instead of leaving a visible call without its files. */
static BOOL trash_targets(NSArray<NSString*>* targets, NSMutableArray<NSString*>* trashed,
                          NSMutableArray<NSString*>* origins) {
    for (NSString* target in targets) {
        NSURL* result = nil;
        if (![NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:target]
                                        resultingItemURL:&result error:NULL]) return NO;
        if (result.path.length) {
            [trashed addObject:result.path];
            [origins addObject:target];
        }
    }
    return YES;
}

/* Deleting a call is all or nothing: whatever already reached the Trash comes
 * back, newest first, so the call stays complete and deletable again. */
static void restore_trashed(NSArray<NSString*>* trashed, NSArray<NSString*>* origins) {
    NSFileManager* files = NSFileManager.defaultManager;
    for (NSInteger index = (NSInteger)trashed.count - 1; index >= 0; index--) {
        NSString* from = trashed[(NSUInteger)index];
        NSString* to = origins[(NSUInteger)index];
        if (![files fileExistsAtPath:from] || [files fileExistsAtPath:to]) continue;
        [files createDirectoryAtPath:to.stringByDeletingLastPathComponent
         withIntermediateDirectories:YES attributes:nil error:NULL];
        [files moveItemAtPath:from toPath:to error:NULL];
    }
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
        NSMutableArray<NSString*>* trashed = [NSMutableArray array];
        NSString* configDirectory = config.stringByDeletingLastPathComponent.stringByStandardizingPath;
        char root[4096] = "";
        ascolto_db_t* settings = NULL;
        if (ascolto_storage_open(config.UTF8String, &settings) == SQLITE_OK) {
            ascolto_storage_read_text(settings, "output_dir", root, sizeof(root));
            ascolto_db_close(settings);
        }
        NSString* archiveRoot = root[0] ? @(root).stringByStandardizingPath : @"";
        NSArray<NSString*>* targets = nil;
        sqlite3* db = open_history_database(config);
        if (db) {
            targets = call_trash_targets(db, sessionID, configDirectory, archiveRoot);
            sqlite3_close(db);
        }
        /* The rows go last: a file that cannot reach the Trash leaves the call
         * visible instead of hiding files that are still in the archive. A
         * failure on either side puts back whatever already moved. */
        NSMutableArray<NSString*>* origins = [NSMutableArray array];
        BOOL deleted = targets && trash_targets(targets, trashed, origins);
        if (deleted) deleted = ascolto_storage_session_delete(config.UTF8String, sessionID) == SQLITE_OK;
        if (!deleted) {
            restore_trashed(trashed, origins);
            [trashed removeAllObjects];
        }
        NSArray<NSString*>* moved = trashed.copy;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(deleted, moved); });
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
