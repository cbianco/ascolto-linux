#import "ready_notifier.h"
#import "strings.h"
#import <UserNotifications/UserNotifications.h>
#include <sqlite3.h>

static dispatch_queue_t readiness_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("ascolto.ready", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSString* database_path(NSString* config) {
    return [config.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"ascolto.sqlite3"];
}

static NSString* text_column(sqlite3_stmt* statement, int index) {
    const unsigned char* value = sqlite3_column_text(statement, index);
    return value ? [NSString stringWithUTF8String:(const char*)value] : nil;
}

static void load_call_readiness(NSString* configPath, int64_t sessionID,
                                void (^completion)(NSString* state, NSString* title, int64_t finishedAt)) {
    if (!completion) return;
    NSString* config = [configPath copy];
    dispatch_async(readiness_queue(), ^{
        NSString* state = @"pending";
        NSString* title = @"";
        int64_t finishedAt = 0;
        sqlite3* db = NULL;
        if (!config.length || sqlite3_open_v2(database_path(config).fileSystemRepresentation, &db,
                                              SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
            if (db) sqlite3_close(db);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(state, title, finishedAt); });
            return;
        }
        sqlite3_busy_timeout(db, 1000);
        sqlite3_stmt* statement = NULL;
        const char* sql =
            "SELECT j.state,"
            ASCOLTO_AUDIO_STATE_SQL ","
            "coalesce(nullif(s.call_title,''),nullif(s.meeting_title,''),s.source_app,''),"
            "CASE WHEN json_valid(s.metadata_json) THEN"
            " json_extract(s.metadata_json,'$.native_transcription_source_session') END,j.finished_at_ms"
            " FROM sessions s LEFT JOIN native_transcription_jobs j ON j.session_id=s.id WHERE s.id=?1";
        if (sqlite3_prepare_v2(db, sql, -1, &statement, NULL) == SQLITE_OK) {
            sqlite3_bind_int64(statement, 1, (sqlite3_int64)sessionID);
            int step = sqlite3_step(statement);
            if (step == SQLITE_ROW) {
                NSString* job = text_column(statement, 0);
                NSString* audio = text_column(statement, 1);
                title = text_column(statement, 2) ?: @"";
                finishedAt = sqlite3_column_int64(statement, 4);
                BOOL version = sqlite3_column_type(statement, 3) != SQLITE_NULL;
                if (version || !job.length) state = @"none";
                else if ([job isEqual:@"failed"] || [job isEqual:@"cancelled"]) state = @"failed";
                else if ([job isEqual:@"completed"]) state = [audio isEqual:@"disabled"] ? @"ready" : audio;
            } else if (step == SQLITE_DONE) {
                state = @"none";
            }
            sqlite3_finalize(statement);
        }
        sqlite3_close(db);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(state, title, finishedAt); });
    });
}

void AscoltoLoadCallReadiness(NSString* configPath, int64_t sessionID,
                              void (^completion)(NSString* state, NSString* title)) {
    if (completion) load_call_readiness(configPath, sessionID, ^(NSString* state, NSString* title, int64_t finishedAt) {
        (void)finishedAt;
        completion(state, title);
    });
}

@implementation AscoltoReadyNotifier {
    NSString* _config;
    void (^_post)(int64_t, NSString*, BOOL);
    NSMutableSet<NSNumber*>* _watched;
    NSMutableDictionary<NSNumber*, NSArray*>* _lastNotice;
    NSMutableDictionary<NSNumber*, NSObject*>* _reading;
    NSDate* _lastPoll;
}

- (instancetype)initWithConfigPath:(NSString*)configPath
                              post:(void (^)(int64_t, NSString*, BOOL))post {
    self = [super init];
    if (!self) return nil;
    _config = [configPath copy];
    _post = [post copy];
    _watched = [NSMutableSet set];
    _lastNotice = [NSMutableDictionary dictionary];
    _reading = [NSMutableDictionary dictionary];
    _interval = 3;
    return self;
}

- (NSUInteger)watchedCount { return _watched.count; }

- (void)watchSession:(int64_t)sessionID {
    if (sessionID <= 0) return;
    [_watched addObject:@(sessionID)];
}

- (void)watchRetry:(int64_t)sessionID {
    [_reading removeObjectForKey:@(sessionID)];
    [self watchSession:sessionID];
}

- (void)poll {
    if (!_watched.count) return;
    NSDate* now = [NSDate date];
    if (_lastPoll && [now timeIntervalSinceDate:_lastPoll] < _interval) return;
    _lastPoll = now;
    __weak AscoltoReadyNotifier* weakSelf = self;
    for (NSNumber* session in _watched.allObjects) {
        if (_reading[session]) continue;
        NSObject* read = [NSObject new];
        _reading[session] = read;
        load_call_readiness(_config, session.longLongValue, ^(NSString* state, NSString* title, int64_t finishedAt) {
            AscoltoReadyNotifier* strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_reading[session] != read) return;
            [strongSelf->_reading removeObjectForKey:session];
            if ([state isEqual:@"pending"]) return;
            [strongSelf->_watched removeObject:session];
            if ([state isEqual:@"none"] || !strongSelf->_post) return;
            NSArray* notice = @[state, @(finishedAt)];
            if ([notice isEqual:strongSelf->_lastNotice[session]]) return;
            strongSelf->_lastNotice[session] = notice;
            strongSelf->_post(session.longLongValue, title, [state isEqual:@"failed"]);
        });
    }
}
@end

/* The delegate lives for the whole run: it shows the banner while Ascolto is
 * frontmost and turns a click into the call's detail. */
@interface AscoltoReadyNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@property (nonatomic, copy) void (^open)(int64_t sessionID);
@property (nonatomic, copy) void (^openImage)(int64_t sessionID, int64_t imageID);
@end

@implementation AscoltoReadyNotificationDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
       willPresentNotification:(UNNotification*)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    (void)center; (void)notification;
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}

- (void)userNotificationCenter:(UNUserNotificationCenter*)center
didReceiveNotificationResponse:(UNNotificationResponse*)response
         withCompletionHandler:(void (^)(void))completionHandler {
    (void)center;
    NSNumber* session = response.notification.request.content.userInfo[@"sessionID"];
    NSNumber* image = response.notification.request.content.userInfo[@"imageID"];
    void (^openImage)(int64_t, int64_t) = self.openImage;
    if (openImage && [session isKindOfClass:NSNumber.class] && [image isKindOfClass:NSNumber.class]) {
        dispatch_async(dispatch_get_main_queue(), ^{ openImage(session.longLongValue, image.longLongValue); });
        completionHandler();
        return;
    }
    void (^open)(int64_t) = self.open;
    if (open && [session isKindOfClass:NSNumber.class])
        dispatch_async(dispatch_get_main_queue(), ^{ open(session.longLongValue); });
    completionHandler();
}
@end

static AscoltoReadyNotificationDelegate* ready_delegate(void) {
    static AscoltoReadyNotificationDelegate* delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ delegate = [AscoltoReadyNotificationDelegate new]; });
    return delegate;
}

/* UNUserNotificationCenter raises outside an app bundle. */
static BOOL notifications_available(void) {
    return NSBundle.mainBundle.bundleIdentifier.length > 0 &&
           [NSBundle.mainBundle.bundlePath.pathExtension isEqual:@"app"];
}

void AscoltoSetImageNotificationHandler(void (^open)(int64_t sessionID, int64_t imageID)) {
    if (!notifications_available()) return;
    ready_delegate().openImage = open;
}

void AscoltoSetReadyNotificationHandler(void (^open)(int64_t sessionID)) {
    if (!notifications_available()) return;
    ready_delegate().open = open;
    UNUserNotificationCenter.currentNotificationCenter.delegate = ready_delegate();
}

void AscoltoPostReadyNotification(int64_t sessionID, NSString* title, BOOL failed) {
    if (!notifications_available()) return;
    UNUserNotificationCenter* center = UNUserNotificationCenter.currentNotificationCenter;
    UNMutableNotificationContent* content = [UNMutableNotificationContent new];
    content.title = failed ? ASTR(@"Call processing failed") : ASTR(@"Transcript ready");
    content.body = title.length ? title : ASTR(@"Unknown call");
    content.userInfo = @{@"sessionID": @(sessionID)};
    /* Silent on purpose: a call may still be running when another one ends. */
    content.sound = nil;
    NSString* identifier = [NSString stringWithFormat:@"call-ready-%lld", (long long)sessionID];
    UNNotificationRequest* request = [UNNotificationRequest requestWithIdentifier:identifier content:content trigger:nil];
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert
                          completionHandler:^(BOOL granted, NSError* error) {
        (void)error;
        if (granted) [center addNotificationRequest:request withCompletionHandler:nil];
    }];
}
