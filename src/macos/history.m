#import "history.h"
#import "strings.h"
#import <sqlite3.h>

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

static NSString* column(sqlite3_stmt* statement, int index) {
    const unsigned char* text = sqlite3_column_text(statement, index);
    return text ? [NSString stringWithUTF8String:(const char*)text] : nil;
}

static void load_calls(NSString* config, NSInteger limit, void (^completion)(NSArray<AscoltoCallRecord*>*)) {
    NSMutableArray<AscoltoCallRecord*>* records = [NSMutableArray array];
    NSString* path = [config stringByDeletingLastPathComponent];
    NSString* database = [path stringByAppendingPathComponent:@"ascolto.sqlite3"];
    sqlite3* db = NULL;
    if (sqlite3_open_v2(database.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, NULL) == SQLITE_OK) {
        const char* sql =
            "SELECT s.id,s.started_at_ms,s.ended_at_ms,s.state,"
            "coalesce(nullif(s.call_title,''),nullif(s.meeting_title,''),s.source_app,''),"
            "(SELECT count(*) FROM speakers p WHERE p.session_id=s.id),"
            "(SELECT a.path FROM artifacts a WHERE a.session_id=s.id AND a.kind='transcript_md' ORDER BY a.id DESC LIMIT 1),"
            "(SELECT a.path FROM artifacts a WHERE a.session_id=s.id AND a.kind='recap_md' AND a.state='ready' ORDER BY a.id DESC LIMIT 1),"
            "(SELECT u.text FROM utterances u WHERE u.session_id=s.id ORDER BY u.start_ms DESC LIMIT 1),"
            "(SELECT group_concat(u.text,' ') FROM utterances u WHERE u.session_id=s.id "
            "OR u.session_id IN (SELECT c.id FROM sessions c WHERE CASE WHEN json_valid(c.metadata_json) "
            "THEN json_extract(c.metadata_json,'$.native_transcription_source_session') END=s.id)) "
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
                record.snippet = column(statement, 8);
                record.transcriptText = column(statement, 9) ?: record.snippet;
                if (record.transcriptPath.length) {
                    record.folderPath = record.transcriptPath.stringByDeletingLastPathComponent;
                    NSString* live = [record.folderPath stringByAppendingPathComponent:@"Live-translation/live-translation.jsonl"];
                    if ([NSFileManager.defaultManager fileExistsAtPath:live]) record.translationPath = live;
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
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("ascolto.history", DISPATCH_QUEUE_SERIAL); });
    NSString* config = [configPath copy];
    dispatch_async(queue, ^{ load_calls(config, limit, completion); });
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
