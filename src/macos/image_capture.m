#import "image_capture.h"
#import "history.h"
#import "strings.h"
#import <AppKit/AppKit.h>
#import <UserNotifications/UserNotifications.h>

NSNotificationName const AscoltoCallImagesChangedNotification = @"AscoltoCallImagesChanged";

@implementation AscoltoCapturedImage
@end

#pragma mark - Screenshots

@implementation AscoltoScreenshotSource {
    NSMetadataQuery* _query;
    NSDate* _since;
    NSMutableSet<NSString*>* _seen;
}
@synthesize found = _found;

- (void)start {
    if (_query) return;
    _since = [NSDate date];
    _seen = [NSMutableSet set];
    _query = [NSMetadataQuery new];
    /* Only captures made from now on: older screenshots never join a call. */
    _query.predicate = [NSPredicate predicateWithFormat:@"kMDItemIsScreenCapture == 1 AND kMDItemContentCreationDate >= %@",
                        [_since dateByAddingTimeInterval:-2]];
    _query.searchScopes = @[NSMetadataQueryLocalComputerScope];
    _query.notificationBatchingInterval = 0.5;
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(queryChanged:) name:NSMetadataQueryDidFinishGatheringNotification object:_query];
    [center addObserver:self selector:@selector(queryChanged:) name:NSMetadataQueryDidUpdateNotification object:_query];
    [_query startQuery];
}

- (void)queryChanged:(NSNotification*)notification {
    (void)notification;
    [_query disableUpdates];
    for (NSUInteger index = 0; index < _query.resultCount; index++) {
        NSMetadataItem* item = [_query resultAtIndex:index];
        NSString* path = [item valueForAttribute:NSMetadataItemPathKey];
        NSDate* date = [item valueForAttribute:(NSString*)kMDItemContentCreationDate];
        if (!path.length || !date || [_seen containsObject:path]) continue;
        [_seen addObject:path];
        AscoltoCapturedImage* image = [AscoltoCapturedImage new];
        image.path = path;
        image.date = date;
        image.source = @"screenshot";
        if (_found) _found(image);
    }
    [_query enableUpdates];
}

- (void)stop {
    if (!_query) return;
    [_query stopQuery];
    [NSNotificationCenter.defaultCenter removeObserver:self name:nil object:_query];
    _query = nil;
}

- (void)dealloc { [self stop]; }
@end

#pragma mark - Clipboard

static NSMutableDictionary<NSNumber*, NSDate*>* clipboard_changes(void) {
    static NSMutableDictionary<NSNumber*, NSDate*>* changes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ changes = [NSMutableDictionary dictionary]; });
    return changes;
}

NSDate* AscoltoClipboardChangeDate(NSInteger changeCount) {
    return clipboard_changes()[@(changeCount)];
}

void AscoltoRememberClipboardChange(NSInteger changeCount, NSDate* date) {
    if (!date) return;
    NSMutableDictionary* changes = clipboard_changes();
    /* A long day of copying stays small: only the recent changes matter. */
    if (changes.count > 500) [changes removeAllObjects];
    changes[@(changeCount)] = date;
}

@implementation AscoltoClipboardSource {
    NSTimer* _timer;
    NSInteger _changeCount;
}
@synthesize found = _found;

- (void)start {
    if (_timer) return;
    /* The image already on the clipboard predates the call. */
    _changeCount = NSPasteboard.generalPasteboard.changeCount;
    __weak AscoltoClipboardSource* weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        [weakSelf poll];
    }];
}

- (void)poll {
    NSPasteboard* pasteboard = NSPasteboard.generalPasteboard;
    NSInteger count = pasteboard.changeCount;
    if (count == _changeCount) return;
    _changeCount = count;
    NSDate* now = [NSDate date];
    AscoltoRememberClipboardChange(count, now);
    /* Types are metadata; the content is read only for an image. */
    NSArray<NSPasteboardType>* types = pasteboard.types;
    if (![types containsObject:NSPasteboardTypePNG] && ![types containsObject:NSPasteboardTypeTIFF]) return;
    /* A file copied in the Finder is not a new image. */
    if ([types containsObject:NSPasteboardTypeFileURL]) return;
    NSData* png = [pasteboard dataForType:NSPasteboardTypePNG];
    if (!png) {
        NSData* tiff = [pasteboard dataForType:NSPasteboardTypeTIFF];
        NSBitmapImageRep* bitmap = tiff ? [NSBitmapImageRep imageRepWithData:tiff] : nil;
        png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    }
    if (!png.length) return;
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
    NSString* folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString* name = [NSString stringWithFormat:@"Clipboard %@.png", [formatter stringFromDate:now]];
    NSString* path = [folder stringByAppendingPathComponent:name];
    if (![png writeToFile:path atomically:YES]) return;
    AscoltoCapturedImage* image = [AscoltoCapturedImage new];
    image.path = path;
    image.date = now;
    image.source = @"clipboard";
    image.temporary = YES;
    if (_found) _found(image);
}

- (void)stop {
    [_timer invalidate];
    _timer = nil;
}

- (void)dealloc { [self stop]; }
@end

#pragma mark - Capture

@implementation AscoltoImageCapture {
    NSString* _config;
    int64_t _session;
    NSDate* _started;
    NSDate* _ended;
    NSDate* _pausedSince;
    NSMutableArray<NSArray<NSDate*>*>* _pauses;
    BOOL _notify;
    BOOL _screenshotsRunning;
    BOOL _clipboardRunning;
    NSTimer* _tailTimer;
}

- (instancetype)initWithConfigPath:(NSString*)configPath {
    if (!(self = [super init])) return nil;
    _config = [configPath copy];
    _tail = 15;
    _pauses = [NSMutableArray array];
    _screenshots = [AscoltoScreenshotSource new];
    _clipboard = [AscoltoClipboardSource new];
    NSString* config = _config;
    _add = ^(int64_t sessionID, AscoltoCapturedImage* image, int64_t offsetMS, void (^done)(int64_t)) {
        AscoltoAddCallImage(config, sessionID, image.path, offsetMS, image.source, image.date, done);
    };
    return self;
}

- (NSDictionary<NSString*, NSNumber*>*)currentCallOptions {
    if (_session <= 0 || _ended) return nil;
    return @{@"imageScreenshots": @(_screenshotsRunning), @"imageClipboard": @(_clipboardRunning), @"imageNotifications": @(_notify)};
}

- (BOOL)watchingScreenshots { return _screenshotsRunning; }
- (BOOL)watchingClipboard { return _clipboardRunning; }

- (void)updateSession:(int64_t)sessionID started:(NSDate*)started paused:(BOOL)paused
          screenshots:(BOOL)screenshots clipboard:(BOOL)clipboard notify:(BOOL)notify {
    NSDate* now = [NSDate date];
    if (sessionID > 0 && sessionID != _session) {
        [self finishNow];
        _session = sessionID;
        _started = started ?: now;
        _ended = nil;
        _pausedSince = nil;
        [_pauses removeAllObjects];
        _notify = notify;
        __weak AscoltoImageCapture* weakSelf = self;
        int64_t session = sessionID;
        void (^found)(AscoltoCapturedImage*) = ^(AscoltoCapturedImage* image) {
            [weakSelf consider:image session:session];
        };
        if (screenshots) {
            _screenshots.found = found;
            [_screenshots start];
            _screenshotsRunning = YES;
        }
        if (clipboard) {
            _clipboard.found = found;
            [_clipboard start];
            _clipboardRunning = YES;
        }
    }
    if (_session <= 0) return;
    if (sessionID == _session) {
        if (paused && !_pausedSince) _pausedSince = now;
        if (!paused && _pausedSince) {
            [_pauses addObject:@[_pausedSince, now]];
            _pausedSince = nil;
        }
        return;
    }
    if (sessionID <= 0 && !_ended) {
        /* The call ended: the clipboard stops now, screenshots after the tail. */
        _ended = now;
        if (_pausedSince) {
            [_pauses addObject:@[_pausedSince, now]];
            _pausedSince = nil;
        }
        [_clipboard stop];
        _clipboardRunning = NO;
        __weak AscoltoImageCapture* weakSelf = self;
        [_tailTimer invalidate];
        _tailTimer = [NSTimer scheduledTimerWithTimeInterval:_tail repeats:NO block:^(NSTimer* timer) {
            (void)timer;
            [weakSelf finishNow];
        }];
    }
}

- (void)finishNow {
    [_tailTimer invalidate];
    _tailTimer = nil;
    [_screenshots stop];
    [_clipboard stop];
    _screenshotsRunning = NO;
    _clipboardRunning = NO;
    _session = 0;
}

/* Inside the call, outside every pause. */
- (BOOL)accepts:(NSDate*)date {
    if (!date || !_started) return NO;
    if ([date compare:_started] == NSOrderedAscending) return NO;
    if (_ended && [date compare:_ended] == NSOrderedDescending) return NO;
    if (_pausedSince && [date compare:_pausedSince] != NSOrderedAscending) return NO;
    for (NSArray<NSDate*>* pause in _pauses)
        if ([date compare:pause[0]] != NSOrderedAscending && [date compare:pause[1]] != NSOrderedDescending) return NO;
    return YES;
}

- (void)consider:(AscoltoCapturedImage*)image session:(int64_t)session {
    if (session != _session || ![self accepts:image.date]) {
        if (image.temporary) [NSFileManager.defaultManager removeItemAtPath:image.path.stringByDeletingLastPathComponent error:NULL];
        return;
    }
    int64_t offset = (int64_t)([image.date timeIntervalSinceDate:_started] * 1000.0);
    BOOL notify = _notify;
    __weak AscoltoImageCapture* weakSelf = self;
    self.add(session, image, MAX(0, offset), ^(int64_t imageID) {
        AscoltoImageCapture* strongSelf = weakSelf;
        if (imageID > 0 && strongSelf.added) strongSelf.added(session, imageID, image, notify);
        if (image.temporary) [NSFileManager.defaultManager removeItemAtPath:image.path.stringByDeletingLastPathComponent error:NULL];
        if (imageID <= 0 || !strongSelf) return;
        [NSNotificationCenter.defaultCenter postNotificationName:AscoltoCallImagesChangedNotification object:nil
                                                        userInfo:@{@"sessionID": @(session)}];
    });
}

- (void)dealloc { [self finishNow]; }
@end

#pragma mark - Notification

static BOOL notifications_available(void) {
    return NSBundle.mainBundle.bundleIdentifier.length > 0 &&
           [NSBundle.mainBundle.bundlePath.pathExtension isEqual:@"app"];
}

void AscoltoPostImageNotification(UNUserNotificationCenter* center, int64_t sessionID, int64_t imageID, NSString* callTitle, NSString* source,
                                  NSString* path, NSDate* date) {
    if (!center) {
        if (!notifications_available()) return;
        center = UNUserNotificationCenter.currentNotificationCenter;
    }
    UNMutableNotificationContent* content = [UNMutableNotificationContent new];
    content.title = [source isEqual:@"screenshot"] ? ASTR(@"Screenshot added") : ASTR(@"Image added");
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterNoStyle;
    formatter.timeStyle = NSDateFormatterMediumStyle;
    NSString* call = callTitle.length ? callTitle : ASTR(@"Unknown call");
    content.body = date ? [NSString stringWithFormat:@"%@ · %@", call, [formatter stringFromDate:date]] : call;
    content.userInfo = @{@"sessionID": @(sessionID), @"imageID": @(imageID)};
    content.threadIdentifier = [NSString stringWithFormat:@"call-images-%lld", (long long)sessionID];
    content.sound = nil;
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL granted, NSError* error) {
        if (!granted || error) return;
        NSFileManager* files = NSFileManager.defaultManager;
        NSURL* folder = nil;
        if (path.length) {
            NSURL* temporary = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
            folder = [temporary URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            NSURL* copy = [folder URLByAppendingPathComponent:path.lastPathComponent];
            if ([files createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions: @0700} error:NULL] &&
                [files copyItemAtURL:[NSURL fileURLWithPath:path] toURL:copy error:NULL]) {
                UNNotificationAttachment* attachment = [UNNotificationAttachment attachmentWithIdentifier:@"image"
                    URL:copy options:nil error:NULL];
                if (attachment) content.attachments = @[attachment];
            }
        }
        NSString* identifier = [NSString stringWithFormat:@"call-image-%lld-%@", (long long)sessionID, NSUUID.UUID.UUIDString];
        UNNotificationRequest* request = [UNNotificationRequest requestWithIdentifier:identifier content:content trigger:nil];
        [center addNotificationRequest:request withCompletionHandler:^(NSError* scheduleError) {
            (void)scheduleError;
            if (folder) [files removeItemAtURL:folder error:NULL];
        }];
    }];
}
